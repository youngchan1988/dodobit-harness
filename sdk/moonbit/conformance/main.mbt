// Conformance runner (sdk/CONTRACT.md §4) for the MoonBit adapter: drives a
// live harness host (mock LLM) through the shared scenario. Env:
// HARNESS_SERVICE_URL. Run with the glue preloaded:
//   NODE_OPTIONS="--require <abs>/glue.cjs" moon run --target js conformance

///|
extern "js" fn conf_env(key : String) -> String? =
  "(k) => process.env[k] !== undefined ? process.env[k] : undefined"

///|
extern "js" fn conf_tmpdir() -> String =
  "() => require('node:os').tmpdir()"

///|
extern "js" fn conf_mkdir(path : String) -> String =
  "(p) => { const fs = require('node:fs'); fs.mkdirSync(p, { recursive: true }); return p; }"

///|
extern "js" fn conf_write_file(path : String, content : String) -> Unit =
  "(p, c) => require('node:fs').writeFileSync(p, c)"

///|
extern "js" fn js_write_count_probe() -> Int =
  "() => globalThis.__mbWsWriteCount()"

///|
extern "js" fn conf_now() -> String =
  "() => String(Date.now())"

///|
extern "js" fn conf_exit(code : Int) -> Unit =
  "(code) => process.exit(code)"

///|
let failures : Array[String] = []

///|
fn assert_check(condition : Bool, message : String) -> Unit {
  if condition {
    println("ok: \{message}")
  } else {
    failures.push(message)
    println("FAIL: \{message}")
  }
}

///|
fn json_get(value : Json, key : String) -> Json {
  match value {
    Object(fields) => fields.get(key).unwrap_or(Json::null())
    _ => Json::null()
  }
}

///|
/// Render a JSON scalar the way TS `String()` does (numbers included —
/// decision-request ids are numbers).
fn json_display(value : Json) -> String {
  match value {
    String(text) => text
    Number(n, ..) => n.to_string()
    True => "true"
    False => "false"
    _ => ""
  }
}

///|
fn json_text(value : Json) -> String {
  match value {
    String(text) => text
    _ => ""
  }
}

///|
fn event_type(frame : Json) -> String {
  @nodejs.session_event_type(frame)
}

///|
/// Filter helper: session-event frames of one session with the given type.
fn is_session_event(frame : Json, session_id : String, type_name : String) -> Bool {
  @nodejs.frame_type(frame) == "session-event" &&
    @nodejs.frame_session_id(frame) == session_id &&
    event_type(frame) == type_name
}

///|
fn durable_event_type(event : Json) -> String {
  match event {
    Object(fields) =>
      match fields.get("type") {
        Some(String(text)) => text
        _ =>
          match fields.get("eventType") {
            Some(String(text)) => text
            _ => ""
          }
      }
    _ => ""
  }
}

///|
/// Does the durable event array contain each of these event types?
fn events_cover(events : Json, wanted : Array[String]) -> Bool {
  let mut saw = true
  for type_name in wanted {
    let mut found = false
    match events {
      Array(items) =>
        for item in items {
          if durable_event_type(item) == type_name {
            found = true
          }
        }
      _ => ()
    }
    if !found {
      saw = false
    }
  }
  saw
}

///|
fn main raise {
  let base_url = match conf_env("HARNESS_SERVICE_URL") {
    Some(url) => url
    None => {
      println("HARNESS_SERVICE_URL is required (e.g. http://127.0.0.1:31080)")
      conf_exit(2)
      ""
    }
  }
  let client : @lib.HarnessClient[@nodejs.NodeTransport] = @lib.HarnessClient::new(
    base_url,
    @nodejs.NodeTransport::new(),
  )

  // 1. health + status (health returns the unwrapped status fields)
  let health = client.health()
  assert_check(
    json_get(health, "initialized") is True,
    "health reports the harness status (\{Json::stringify(health)})",
  )
  let _ = client.status()
  println("ok: status answers with payload")

  // 2. config + policy (land on ask for the decision steps)
  let config = client.get_config()
  assert_check(json_text(json_get(config, "mode")) == "mock", "config reports mock mode")
  let _ = client.set_policy("ask")
  let _ = client.set_policy("never")
  let _ = client.set_policy("ask")
  println("ok: policy toggled ask → never → ask")

  // 3. websocket: hello + ping/pong
  let ws_url = base_url.replace(old="http", new="ws") + "/ws"
  let stream = @nodejs.HarnessStream::connect(ws_url)
  let hello = stream.wait_for(frame => @nodejs.frame_type(frame) == "hello", 5000) catch {
    error =>
      match error {
        @lib.HarnessError(failure) => {
          println("HELLO_ERR: \{failure.message} frames=\{stream.frames().length()} wc=\{js_write_count_probe()}")
          conf_exit(1)
          Json::null()
        }
      }
  }
  assert_check(
    json_text(json_get(hello, "mode")) == "mock",
    "hello frame received (\{Json::stringify(hello)})",
  )
  let _ = stream.ping(timeout_ms=5000)
  println("ok: ping answered with pong")

  // 4. session on a seeded workspace
  let workspace = conf_mkdir("\{conf_tmpdir()}/dodobit-mb-\{conf_now()}")
  conf_write_file("\{workspace}/notes.txt", "hello world\nsecond line\n")
  let created = client.create_session(cwd=workspace)
  let session_id = json_text(json_get(created, "sessionId"))
  assert_check(session_id != "", "session created (\{session_id})")

  // 5. message turn with live WS streaming
  let _ = client.send_message(session_id, "你好 adapter")
  let _ = stream.wait_for(frame => is_session_event(frame, session_id, "turn/start"), 8000)
  let _ = stream.wait_for(
    frame =>
      is_session_event(frame, session_id, "assistant/message") &&
        Json::stringify(frame).contains("你好 adapter"),
    8000,
  )
  println("ok: assistant echo streamed over WS")
  let _ = stream.wait_for(frame => is_session_event(frame, session_id, "turn/end"), 8000)
  println("ok: turn lifecycle streamed (turn/start → assistant/message → turn/end)")
  let events = client.get_session_events(session_id)
  assert_check(events_cover(events, ["user/message", "assistant/message"]), "durable events recorded")

  // 6. uploads + parts + attachment read-back
  let png = @base64.decode(
    "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==",
  )
  let file_receipt = client.upload_file(
    @utf8.encode("attachment file body"),
    "notes-upload.txt",
    session_id=Some(session_id),
  )
  let image_receipt = client.upload_file(
    png,
    "pixel.png",
    session_id=Some(session_id),
    media_type=Some("image/png"),
  )
  let file_attachment = json_get(file_receipt, "attachment")
  let image_attachment = json_get(image_receipt, "attachment")
  assert_check(
    json_text(json_get(file_receipt, "receiptId")) != "" &&
      json_text(json_get(file_attachment, "name")) == "notes-upload.txt",
    "file upload receipt (\{Json::stringify(file_receipt)})",
  )
  assert_check(
    json_text(json_get(image_attachment, "mediaType")) == "image/png",
    "image upload staged as png",
  )
  let image_id = json_text(json_get(image_attachment, "attachmentId"))
  let _ = client.send_message_parts(
    session_id,
    "看这张图",
    Json::array([
      Json::object({ "type": Json::string("text"), "text": Json::string("看这张图") }),
      Json::object({
        "type": Json::string("image"),
        "receiptId": Json::string(json_text(json_get(image_receipt, "receiptId"))),
      }),
      Json::object({
        "type": Json::string("file"),
        "receiptId": Json::string(json_text(json_get(file_receipt, "receiptId"))),
      }),
    ]),
  )
  let _ = stream.wait_for(frame => is_session_event(frame, session_id, "turn/end"), 8000)
  let parts_events = client.get_session_events(session_id)
  assert_check(
    Json::stringify(parts_events).contains(image_id) &&
      Json::stringify(parts_events).contains("notes-upload.txt"),
    "durable parts event carries both attachment refs",
  )
  let round_trip = client.get_attachment(image_id)
  assert_check(round_trip == png, "attachment read-back round-trips the bytes")

  // 7. rename reflected in the listing + session/title frame
  let _ = client.rename_session(session_id, "适配器会话")
  let listed = client.list_sessions()
  let mut renamed = false
  match listed {
    Array(rows) =>
      for row in rows {
        if json_text(json_get(row, "id")) == session_id &&
          json_text(json_get(row, "title")) == "适配器会话" {
          renamed = true
        }
      }
    _ => ()
  }
  assert_check(renamed, "listing shows the renamed title")
  let _ = stream.wait_for(frame => event_type(frame) == "session/title", 8000)
  println("ok: rename streamed as session/title")

  // 8. tool mode — ptc on this session, native on a fresh one
  let _ = client.set_tool_mode(session_id, "ptc")
  let native_session = client.create_session(cwd="")
  let _ = client.set_tool_mode(json_text(json_get(native_session, "sessionId")), "native")
  println("ok: tool-mode ptc set; a fresh session takes native")

  // 9. references
  let all_refs = client.list_references(session_id=Some(session_id), query="")
  let mut saw_notes = false
  match all_refs {
    Array(items) =>
      for item in items {
        if json_text(json_get(item, "path")) == "notes.txt" {
          saw_notes = true
        }
      }
    _ => ()
  }
  assert_check(saw_notes, "references list the seeded file")
  let filtered = client.list_references(session_id=Some(session_id), query="notes")
  let mut filtered_ok = false
  match filtered {
    Array(items) =>
      if items.length() >= 1 {
        filtered_ok = true
        for item in items {
          if !Json::stringify(item).contains("notes") {
            filtered_ok = false
          }
        }
      }
    _ => ()
  }
  assert_check(filtered_ok, "reference query filters")

  // 10. skills: create → catalog → delete
  let _ = client.create_skill(
    Json::object({
      "name": Json::string("sdk-greeter"),
      "description": Json::string("Says hello from the moonbit conformance run"),
    }),
  )
  let catalog = client.list_skills(session_id=Some(session_id))
  assert_check(Json::stringify(catalog).contains("sdk-greeter"), "created skill appears in the catalog")
  let _ = client.list_managed_skills()
  println("ok: managed browse list answers")
  let _ = client.delete_skill("sdk-greeter")
  let catalog_after = client.list_skills(session_id=Some(session_id))
  assert_check(!Json::stringify(catalog_after).contains("sdk-greeter"), "deleted skill leaves the catalog")

  // 11. workspaces — a session joins an account at creation time
  let workspace_created = client.create_workspace(workspace)
  let workspace_id = json_text(json_get(json_get(workspace_created, "workspace"), "id"))
  assert_check(workspace_id != "", "workspace created (\{Json::stringify(workspace_created)})")
  let _ = client.rename_workspace(workspace_id, "MoonBit 工作区")
  let member_session = client.create_session(cwd=workspace)
  let member_id = json_text(json_get(member_session, "sessionId"))
  let _ = client.insert_session_before(workspace_id, member_id)
  let _ = client.reorder_workspace(workspace_id)
  let workspaces = client.list_workspaces()
  let workspaces_json = Json::stringify(workspaces)
  assert_check(
    workspaces_json.contains("MoonBit 工作区") && workspaces_json.contains(member_id),
    "workspace rename + session membership visible in the listing",
  )
  let _ = client.delete_workspace(workspace_id)
  println("ok: workspace lifecycle complete")

  // 12. fork
  let forked = client.fork_session(session_id)
  let child_id = json_text(json_get(forked, "sessionId"))
  assert_check(child_id != "" && child_id != session_id, "session forked (\{child_id})")
  let child_events = client.get_session_events(child_id)
  assert_check(Json::stringify(child_events).contains("user/message"), "forked child inherits the conversation prefix")

  // 13. decisions on a fresh native-mode session (decision-request frames
  // carry sessionId:""); turns run in background workers so the decision can
  // be answered mid-flight, mirroring the TS floating promise.
  let decision_session = client.create_session(cwd="")
  let decision_id = json_text(json_get(decision_session, "sessionId"))
  let allow_cursor = stream.frames().length()
  let allow_handle = @nodejs.turn_start(base_url, decision_id, "/run 审批回声")
  let approval = stream.wait_for(frame => @nodejs.frame_type(frame) == "decision-request", 15000, from_index=allow_cursor)
  assert_check(
    json_text(json_get(approval, "kind")) == "approval" &&
      json_text(json_get(json_get(approval, "body"), "toolName")) == "host_echo",
    "approval decision requested (\{Json::stringify(approval)})",
  )
  let _ = client.answer_decision(
    json_display(json_get(approval, "id")),
    Json::object({ "action": Json::string("allow") }),
  )
  let allow_result = @nodejs.turn_join(allow_handle, timeout_ms=15000)
  assert_check(json_text(json_get(allow_result, "error")) == "", "approved turn completed")
  let _ = stream.wait_for(
    frame =>
      is_session_event(frame, decision_id, "assistant/message") &&
        Json::stringify(frame).contains("审批回声"),
    8000,
  )
  println("ok: approval allow flow completed")
  let reject_cursor = stream.frames().length()
  let reject_handle = @nodejs.turn_start(base_url, decision_id, "/run 不要通过")
  let rejection = stream.wait_for(frame => @nodejs.frame_type(frame) == "decision-request", 15000, from_index=reject_cursor)
  assert_check(json_text(json_get(rejection, "kind")) == "approval", "second approval requested")
  let _ = client.answer_decision(
    json_display(json_get(rejection, "id")),
    Json::object({ "action": Json::string("reject") }),
  )
  let reject_result = @nodejs.turn_join(reject_handle, timeout_ms=15000) catch {
    error =>
      match error {
        @lib.HarnessError(failure) => {
          println("REJECT_JOIN_ERR: \{failure.message}")
          conf_exit(1)
          Json::null()
        }
      }
  }
  assert_check(json_text(json_get(reject_result, "error")) == "", "rejected turn still completes")
  let _ = stream.wait_for(
    frame =>
      is_session_event(frame, decision_id, "assistant/message") &&
        Json::stringify(frame).contains("tool:"),
    8000,
  ) catch {
    error =>
      match error {
        @lib.HarnessError(failure) => {
          println("REJECT_WAIT_ERR: \{failure.message} frames=\{stream.frames().length()}")
          conf_exit(1)
          Json::null()
        }
      }
  }
  println("ok: approval reject flow completed")

  // 14. cancel mid-turn
  let cancel_cursor = stream.frames().length()
  let cancel_handle = @nodejs.turn_start(base_url, decision_id, "别跑完")
  let _ = stream.wait_for(frame => is_session_event(frame, decision_id, "turn/start"), 8000, from_index=cancel_cursor)
  let _ = client.cancel_session(decision_id)
  let cancelled_result = @nodejs.turn_join(cancel_handle, timeout_ms=15000)
  assert_check(json_text(json_get(cancelled_result, "error")) == "", "cancelled call returns ok")
  let cancel_events = client.get_session_events(decision_id)
  let mut last_turn_end = ""
  match cancel_events {
    Array(items) =>
      for item in items {
        if durable_event_type(item) == "turn/end" {
          last_turn_end = Json::stringify(item)
        }
      }
    _ => ()
  }
  assert_check(last_turn_end.contains("cancelled"), "cancelled turn surfaces the abort")

  // 15. delete
  let _ = client.delete_session(session_id)
  let listed_after = client.list_sessions()
  let mut gone = true
  match listed_after {
    Array(rows) =>
      for row in rows {
        if json_text(json_get(row, "id")) == session_id {
          gone = false
        }
      }
    _ => ()
  }
  assert_check(gone, "deleted session gone from the listing")
  let _ = stream.wait_for(
    frame =>
      @nodejs.frame_type(frame) == "session-deleted" &&
        @nodejs.frame_session_id(frame) == session_id,
    5000,
  )
  println("ok: delete broadcast received")

  // 16. remaining listings
  let _ = client.list_plugins()
  let _ = client.list_mcp_servers()
  let _ = client.list_market_indexes()
  println("ok: plugin/mcp/market listings answer")

  // 17. providers + endpoint probe failure path
  let _ = client.list_providers()
  let _ = client.update_providers(
    Json::array([
      Json::object({
        "op": Json::string("set"),
        "route": Json::string("mb-conformance"),
        "profile": Json::object({ "baseUrl": Json::string("https://mb.example/v1") }),
      }),
    ]),
  )
  assert_check(
    Json::stringify(client.list_providers()).contains("mb-conformance"),
    "provider profile stored",
  )
  let _ = client.update_providers(
    Json::array([
      Json::object({ "op": Json::string("unset"), "route": Json::string("mb-conformance") }),
    ]),
  )
  assert_check(
    !Json::stringify(client.list_providers()).contains("mb-conformance"),
    "provider profile removed",
  )
  let mut probe_error = ""
  let _ = client.endpoint_models(Json::object({ "baseURL": Json::string("http://127.0.0.1:1") })) catch {
    error =>
      match error {
        @lib.HarnessError(failure) => {
          probe_error = failure.message
          Json::null()
        }
      }
  }
  assert_check(
    probe_error.contains("could not reach"),
    "unreachable endpoint probe fails (\{probe_error})",
  )
  println("ok: providers + endpoint probe behavior verified")

  stream.close()

  if failures.length() > 0 {
    println("\n\{failures.length()} conformance failure(s):")
    for failure in failures {
      println(" - \{failure}")
    }
    conf_exit(1)
  }
  println("\nconformance: all checks passed")
}
