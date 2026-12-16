// The HTTP API surface: every CONTRACT.md route through the ABI, the
// registries, and the stores. Envelope `{ok, data|error}` everywhere, CORS
// `*`, 404 fallback `no route: <METHOD> <path>`.

///|
/// Bind the HTTP listener and run the accept loop forever. Returns the
/// bound port (callers may pass 0 for an ephemeral port).
pub async fn serve_http(service : Service, port : Int) -> Int raise {
  let server = @http.Server(@socket.Addr::parse("127.0.0.1:\{port}"))
  let bound = server.addr().port()
  @stdio.stderr.write("HOST_READY port=\{bound}\n")
  server.run_forever(allow_failure=true) <| (request, body, conn) => {
    route_and_respond(service, request, body, conn)
  }
  bound
}

///|
async fn route_and_respond(
  service : Service,
  request : @http.Request,
  body : &@io.Reader,
  conn : @http.ServerConnection,
) -> Unit {
  let full_path = request.path
  let (raw_path, query) = split_query(full_path)
  // WebSocket upgrade: handled before any response is sent.
  if raw_path == "/ws" {
    handle_ws(service, request, conn)
    return
  }
  let path = percent_decode(raw_path)
  let segments : Array[String] = path
    .split("/")
    .collect()
    .map(fn(v) { v.to_string() })
    .filter(fn(v) { v != "" })
  let verb = method_name(request.meth)
  let reply : HttpReply = try {
    route_dispatch(service, verb, path, segments, query, request, body)
  } catch {
    error =>
      match error {
        AbiError(message) => {
          // ABI-level refusal passes through at HTTP 200 (JS parity).
          let body : Json = Json::object({
            "ok": Json::boolean(false),
            "error": Json::string(message),
          })
          { status: 200, body, extra: Map::new(), raw: None }
        }
        other => {
          let message = error_text(other)
          envelope_http(Json::null(), status_for_error(message), message)
        }
      }
  }
  match reply.raw {
    Some(bytes) =>
      send_bytes(conn, reply.status, bytes, "application/octet-stream", reply.extra)
    None => send_envelope(conn, reply.status, reply.body, reply.extra)
  }
}

///|
fn method_name(meth : @http.RequestMethod) -> String {
  match meth {
    Get => "GET"
    Head => "HEAD"
    Post => "POST"
    Put => "PUT"
    Delete => "DELETE"
    Connect => "CONNECT"
    Options => "OPTIONS"
    Trace => "TRACE"
    Patch => "PATCH"
  }
}

///|
fn split_query(path : String) -> (String, Map[String, String]) {
  let query : Map[String, String] = Map::new()
  match path.split_once("?") {
    Some(pair) => {
      for piece in pair.1.split("&") {
        let piece_text = piece.to_string()
        match piece_text.split_once("=") {
          Some(kv) => {
            let _ = query.set(percent_decode(kv.0.to_string()), percent_decode(kv.1.to_string()))
          }
          None => {
            let _ = query.set(percent_decode(piece_text), "")
          }
        }
      }
      (pair.0.to_string(), query)
    }
    None => (path, query)
  }
}

///|
pub fn percent_decode(text : String) -> String {
  let bytes = @utf8.encode(text)
  let out : FixedArray[Byte] = FixedArray::make(bytes.length(), b'\x00')
  let mut out_len = 0
  let mut i = 0
  while i < bytes.length() {
    let b = bytes[i]
    if b == b'%' && i + 2 < bytes.length() {
      let hi = hex_value(bytes[i + 1])
      let lo = hex_value(bytes[i + 2])
      if hi >= 0 && lo >= 0 {
        out[out_len] = ((hi << 4) + lo).to_byte()
        out_len += 1
        i += 3
        continue
      }
    }
    if b == b'+' {
      out[out_len] = b' '
      out_len += 1
      i += 1
      continue
    }
    out[out_len] = b
    out_len += 1
    i += 1
  }
  @utf8.decode_lossy(Bytes::from_fixedarray(out, len=out_len).clamped_view())
}

///|
fn hex_value(b : Byte) -> Int {
  if b >= b'0' && b <= b'9' {
    b.to_int() - b'0'.to_int()
  } else if b >= b'a' && b <= b'f' {
    b.to_int() - b'a'.to_int() + 10
  } else if b >= b'A' && b <= b'F' {
    b.to_int() - b'A'.to_int() + 10
  } else {
    -1
  }
}

///|
/// One route reply: status, body JSON, extra headers.
pub struct HttpReply {
  status : Int
  body : Json
  extra : Map[String, String]
  raw : Bytes?
}

///|
fn envelope_http(data : Json, status : Int, error : String) -> HttpReply {
  let body : Json = if status < 400 {
    Json::object({ "ok": Json::boolean(true), "data": data })
  } else {
    Json::object({ "ok": Json::boolean(false), "error": Json::string(error) })
  }
  { status, body, extra: Map::new(), raw: None }
}

///|
fn ok_reply(data : Json) -> HttpReply {
  envelope_http(data, 200, "")
}

///|
fn err_reply(status : Int, error : String) -> HttpReply {
  envelope_http(Json::null(), status, error)
}

///|
async fn send_envelope(
  conn : @http.ServerConnection,
  status : Int,
  body : Json,
  extra : Map[String, String],
) -> Unit {
  // Raw UTF-8 wire form (Json::stringify would escape CJK and break the
  // SDK conformance's raw-text assertions).
  send_bytes(conn, status, @utf8.encode(json_to_wire(body)), "application/json", extra)
}

///|
async fn send_bytes(
  conn : @http.ServerConnection,
  status : Int,
  payload : Bytes,
  content_type : String,
  extra : Map[String, String],
) -> Unit {
  let headers : Map[@http.CaseInsensitiveString, String] = Map::new()
  let _ = headers.set("Content-Type", content_type)
  let _ = headers.set("Access-Control-Allow-Origin", "*")
  let _ = headers.set("Content-Length", payload.length().to_string())
  for key, value in extra {
    let _ = headers.set(key, value)
  }
  let reason = if status == 200 {
    "OK"
  } else if status == 404 {
    "Not Found"
  } else if status == 400 {
    "Bad Request"
  } else if status == 409 {
    "Conflict"
  } else if status == 410 {
    "Gone"
  } else if status == 415 {
    "Unsupported Media Type"
  } else if status == 503 {
    "Service Unavailable"
  } else if status == 502 {
    "Bad Gateway"
  } else {
    "Error"
  }
  conn.send_response(status, reason, extra_headers=headers)
  conn.write(payload)
  conn.end_response()
}

///|
async fn read_json_body(body : &@io.Reader) -> Json raise {
  let text : String = try {
    body.read_all().text()
  } catch {
    _ => ""
  }
  if text.trim().is_empty() {
    return Json::null()
  }
  @json.parse(text)
}

///|
/// The worker as an Option for route handlers that tolerate downtime.
fn require_worker(service : Service) -> Worker raise {
  match service.worker.val {
    Some(worker) => worker
    None => raise Failure("harness worker not ready")
  }
}

///|
/// Call an ABI export, unwrapping the inner `{ok, data|error}` envelope:
/// ok → data; error → Failure with the envelope error text (routes turn
/// that into `{ok:false, error}` at HTTP 200 like the JS host).
async fn abi_data(
  service : Service,
  session : String,
  fn_name : String,
  args : Array[String],
) -> Json raise {
  let envelope = service_call(service, session, fn_name, args)
  if envelope_ok(envelope) {
    match envelope {
      Object(fields) => fields.get("data").unwrap_or(Json::null())
      _ => Json::null()
    }
  } else {
    let message = match envelope {
      Object(fields) =>
        match fields.get("error") {
          Some(String(text)) => text
          _ => "abi call failed"
        }
      _ => "abi call failed"
    }
    raise AbiError(message)
  }
}

///|
/// An ABI-level refusal: HTTP 200 with `{ok:false, error}` (the JS host
/// passes wasm errors through unchanged).
pub suberror AbiError {
  AbiError(String)
}

///|
impl Show for AbiError with output(self, logger) {
  match self {
    AbiError(message) => logger.write_string(message)
  }
}

///|
async fn route_dispatch(
  service : Service,
  verb : String,
  path : String,
  segments : Array[String],
  query : Map[String, String],
  _request : @http.Request,
  body : &@io.Reader,
) -> HttpReply raise {
  match (verb, segments) {
    ("GET", ["healthz"]) => {
      match service.worker.val {
        Some(worker) =>
          if !worker.alive {
            return err_reply(503, "harness worker not ready")
          }
        None => return err_reply(503, "harness worker not ready")
      }
      let status = match service.worker.val {
        Some(worker) => worker.status
        None => Json::null()
      }
      let fields : Map[String, Json] = Map::new()
      fields["uptime_s"] = Json::number(
        ((@async.now() - service.boot_ms) / 1000L).to_double(),
      )
      match status {
        Object(entries) =>
          for key, value in entries {
            let _ = fields.set(key, value)
          }
        _ => ()
      }
      ok_reply(Json::object(fields))
    }
    ("GET", ["api", "status"]) =>
      ok_reply(abi_data(service, "", "abi_status", [""]))
    ("PUT", ["api", "policy"]) => {
      let payload = read_json_body(body)
      let policy = json_string(payload, "policy")
      if policy != "ask" && policy != "never" {
        return err_reply(400, "policy must be \"ask\" or \"never\"")
      }
      ok_reply(
        abi_data(
          service,
          "",
          "abi_set_approval_policy",
          [Json::object({ "policy": Json::string(policy) }).stringify()],
        ),
      )
    }
    ("GET", ["api", "config"]) => {
      let runtime = service.config.val
      let out : Map[String, Json] = Map::new()
      let mut has_api_key = false
      match runtime {
        Object(entries) =>
          for key, value in entries {
            if key == "apiKey" {
              match value {
                String(text) => has_api_key = text != ""
                _ => has_api_key = false
              }
              continue
            }
            if key == "providers" {
              continue
            }
            let _ = out.set(key, value)
          }
        _ => ()
      }
      let _ = out.set("hasApiKey", Json::boolean(has_api_key))
      ok_reply(Json::object(out))
    }
    ("PUT", ["api", "config"]) => {
      let payload = read_json_body(body)
      let merged = merge_config(service.config.val, payload)
      service.config.val = merged
      // push the runtime-relevant patch to the worker
      let patch : Map[String, Json] = Map::new()
      match merged {
        Object(entries) =>
          for key, value in entries {
            if key == "mode" || key == "provider" || key == "model" || key == "baseUrl" || key == "apiKey" || key == "headers" {
              let _ = patch.set(key, value)
            }
          }
        _ => ()
      }
      ok_reply(
        abi_data(service, "", "abi_set_llm_config", [Json::object(patch).stringify()]),
      )
    }
    ("POST", ["api", "service", "restart"]) =>
      if service.turn_busy {
        err_reply(409, "service/busy")
      } else {
        ok_reply(
          Json::object({
            "restarted": Json::boolean(true),
            "plugins": Json::number(0.0),
          }),
        )
      }
    ("POST", ["api", "decisions"]) => err_reply(404, "no route")
    ("POST", ["api", "decisions", _id]) => {
      let answer = read_json_body(body)
      let id = segments[2]
      let delivered = deliver_decision(service, id, answer)
      if delivered {
        ok_reply(Json::object({ "delivered": Json::boolean(true) }))
      } else {
        err_reply(410, "decision expired or unknown")
      }
    }
    ("GET", ["api", "sessions"]) =>
      ok_reply(abi_data(service, "", "abi_list_sessions", [""]))
    ("POST", ["api", "sessions"]) => {
      let payload = read_json_body(body)
      let cwd = json_string(payload, "cwd")
      let created = abi_data(service, "", "abi_create_session", [cwd])
      match created {
        Object(fields) =>
          match fields.get("sessionId") {
            Some(String(session_id)) => {
              let _ = service.session_cwds.set(session_id, cwd)
              service.workspace_registry().attach_session(session_id, cwd)
            }
            _ => ()
          }
        _ => ()
      }
      ok_reply(created)
    }
    ("GET", ["api", "sessions", session_id, "events"]) =>
      ok_reply(abi_data(service, "", "abi_get_session", [session_id]))
    ("POST", ["api", "sessions", session_id, "messages"]) => {
      let payload = read_json_body(body)
      let text = json_string(payload, "text")
      let parts = match payload {
        Object(fields) => fields.get("parts")
        _ => None
      }
      service.turn_busy = true
      let reply = if parts is Some(Array(_)) {
        let resolved = resolve_parts(service, parts.unwrap())
        abi_data(service, session_id, "abi_send_message_parts", [
          session_id,
          resolved.stringify(),
        ])
      } else {
        abi_data(service, session_id, "abi_send_message", [session_id, text])
      }
      service.turn_busy = false
      ok_reply(reply)
    }
    ("POST", ["api", "sessions", session_id, "rename"]) => {
      let payload = read_json_body(body)
      ok_reply(
        abi_data(service, session_id, "abi_rename_session", [
          session_id,
          json_string(payload, "title"),
        ]),
      )
    }
    ("POST", ["api", "sessions", session_id, "compact"]) =>
      ok_reply(abi_data(service, session_id, "abi_compact_session", [session_id]))
    ("POST", ["api", "sessions", session_id, "fork"]) => {
      let payload = read_json_body(body)
      let at_seq = match payload {
        Object(fields) => fields.get("atSeq")
        _ => None
      }
      let boundary = match at_seq {
        Some(value) => value.stringify()
        None => ""
      }
      ok_reply(abi_data(service, session_id, "abi_fork_session", [session_id, boundary]))
    }
    ("POST", ["api", "sessions", session_id, "tool-mode"]) => {
      let payload = read_json_body(body)
      ok_reply(
        abi_data(service, session_id, "abi_set_tool_mode", [
          session_id,
          json_string(payload, "mode"),
        ]),
      )
    }
    ("POST", ["api", "sessions", session_id, "cancel"]) => {
      cancel_session(service, session_id)
      ok_reply(Json::object({ "cancelling": Json::boolean(true) }))
    }
    ("DELETE", ["api", "sessions", session_id]) => {
      let result = abi_data(service, session_id, "abi_delete_session", [session_id])
      service.bus.publish(
        Json::object({
          "type": Json::string("session-deleted"),
          "sessionId": Json::string(session_id),
        }),
      )
      ok_reply(result)
    }
    ("POST", ["api", "session", "uploadFileBinary"]) => {
      let name = query.get("name").unwrap_or("upload.bin")
      let media_type = query.get("mediaType").unwrap_or("")
      let bytes = body.read_all().binary()
      let receipt = service.store_attachment(name, media_type, bytes)
      let _ = service.receipts.set(receipt.receipt_id, receipt.attachment)
      ok_reply(
        Json::object({
          "receiptId": Json::string(receipt.receipt_id),
          "attachment": receipt.attachment,
        }),
      )
    }
    ("GET", ["api", "attachments", attachment_id]) => {
      let bytes = service.read_attachment(attachment_id)
      match bytes {
        Some(bytes) => {
          let reply = err_reply(200, "")
          let headers : Map[String, String] = Map::new()
          let _ = headers.set("Content-Type", "application/octet-stream")
          { status: 200, body: Json::null(), extra: headers, raw: Some(bytes) }
        }
        None => err_reply(404, "unknown attachment")
      }
    }
    ("GET", ["api", "references"]) => {
      let session_id = query.get("sessionId").unwrap_or("")
      let q = query.get("q").unwrap_or("")
      ok_reply(list_references(service, session_id, q))
    }
    ("GET", ["api", "skills"]) => {
      let session_id = query.get("sessionId").unwrap_or("")
      ok_reply(abi_data(service, session_id, "abi_list_skills", [session_id]))
    }
    _ =>
      try {
        let registry_reply = route_registries(service, verb, segments, query, body)
        match registry_reply {
          Some(reply) => reply
          None =>
            err_reply(
              404,
              "no route: \{verb} \{path}",
            )
        }
      } catch {
        error =>
          match error {
            AbiError(message) => {
              // ABI-level refusal passes through at HTTP 200 (JS parity).
              let refused : Json = Json::object({
                "ok": Json::boolean(false),
                "error": Json::string(message),
              })
              { status: 200, body: refused, extra: Map::new(), raw: None }
            }
            other => envelope_http(Json::null(), 500, error_text(other))
          }
      }
  }
}

///|
/// Resolve upload receipt refs into the wire form the ABI admits:
/// `{type:"text",text}` / `{type:"image",attachment:{…}}` /
/// `{type:"file",attachment:{…}}` (JS host resolveAttachments).
fn resolve_parts(service : Service, parts : Json) -> Json raise {
  let out : Array[Json] = []
  match parts {
    Array(items) =>
      for item in items {
        let kind = json_string(item, "type")
        let receipt_id = json_string(item, "receiptId")
        if kind == "text" {
          out.push(item)
        } else if (kind == "image" || kind == "file") && receipt_id != "" {
          match service.receipts.get(receipt_id) {
            Some(attachment) =>
              out.push(
                Json::object({
                  "type": Json::string(kind),
                  "attachment": attachment,
                }),
              )
            None => raise AbiError("unknown receipt: \{receipt_id}")
          }
        } else {
          raise AbiError("parts admit only text, image, and file blocks")
        }
      }
    _ => raise AbiError("parts must be a JSON array")
  }
  Json::array(out)
}

///|
fn merge_config(current : Json, patch : Json) -> Json {
  let fields : Map[String, Json] = match current {
    Object(entries) => entries
    _ => Map::new()
  }
  match patch {
    Object(entries) =>
      for key, value in entries {
        let _ = fields.set(key, value)
      }
    _ => ()
  }
  Json::object(fields)
}

///|
/// File-reference candidates for the composer `@` menu: relative paths under
/// the session cwd (files and drillable directories), substring-filtered by
/// the query on the full relative path, capped at 50. Folders render with a
/// trailing slash.
async fn list_references(
  service : Service,
  session_id : String,
  query : String,
) -> Json {
  let cwd = service.session_cwds.get(session_id).unwrap_or("")
  if cwd == "" || !@fs.exists(cwd) {
    return Json::array([])
  }
  let q = query.trim().to_string().to_lower()
  let walk : ReferencesWalk = { results: [], overflow: false, q }
  visit_references(walk, cwd, "")
  Json::array(walk.results)
}

///|
/// Mutable accumulator for the reference walk (local fns cannot be async).
priv struct ReferencesWalk {
  results : Array[Json]
  mut overflow : Bool
  q : String
}

///|
async fn visit_references(walk : ReferencesWalk, abs : String, rel : String) -> Unit {
  if walk.overflow || walk.results.length() >= REFERENCE_MAX_RESULTS {
    walk.overflow = true
    return
  }
  let entries : Array[String] = try {
    @fs.readdir(abs, include_hidden=true)
  } catch {
    _ => return
  }
  for name in entries {
    if walk.overflow || walk.results.length() >= REFERENCE_MAX_RESULTS {
      walk.overflow = true
      return
    }
    if is_skip_dir(name) {
      continue
    }
    let rel_path = if rel == "" { name } else { "\{rel}/\{name}" }
    let entry_abs = "\{abs}/\{name}"
    let kind : @fs.FileKind = try {
      @fs.kind(entry_abs)
    } catch {
      _ => continue
    }
    match kind {
      Directory => {
        if walk.q == "" || rel_path.to_lower().contains(walk.q) {
          walk.results.push(
            Json::object({
              "path": Json::string("\{rel_path}/"),
              "kind": Json::string("folder"),
            }),
          )
        }
        visit_references(walk, entry_abs, rel_path)
      }
      Regular =>
        if walk.q == "" || rel_path.to_lower().contains(walk.q) {
          walk.results.push(
            Json::object({
              "path": Json::string(rel_path),
              "kind": Json::string("file"),
            }),
          )
        }
      _ => ()
    }
  }
}
