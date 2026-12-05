// The seam server: serves the worker's blocking seam requests (fs, exec,
// llm, decision) over the loopback connection. The worker is strictly
// sequential — one outstanding request — so replies need no ordering guard;
// each request is handled in its own task so the control channel and HTTP
// stay live while a turn runs.

///|
pub async fn serve_seams(
  group : @async.TaskGroup[Unit],
  service : Service,
  listener : @socket.TcpServer,
) -> Unit {
  while true {
    let accepted = listener.accept()
    let tcp = accepted.0
    group.spawn_bg(no_wait=true) <| () => {
      handle_seam_conn(service, tcp)
    }
  }
}

///|
async fn handle_seam_conn(service : Service, tcp : @socket.Tcp) -> Unit {
  while true {
    let line = tcp.read_until("\n")
    match line {
      None => return
      Some(text) => {
        let trimmed = text.trim().to_string()
        if trimmed.is_empty() {
          continue
        }
        let request : @proto.SeamRequest = try {
          @proto.parse_seam_line(trimmed)
        } catch {
          error => {
            eprintln_host("bad seam request: \{error}")
            continue
          }
        }
        handle_seam_request(service, tcp, request)
      }
    }
  }
}

///|
async fn handle_seam_request(
  service : Service,
  tcp : @socket.Tcp,
  request : @proto.SeamRequest,
) -> Unit {
  match request {
    @proto.Fs(id, op, session_id, content) => {
      let reply = fs_seam_reply(service, id, op, session_id, content)
      tcp.write("\{@proto.encode_seam_reply(reply)}\n")
    }
    @proto.Exec(id, exec_request) => {
      let raw = exec_dispatch(service, exec_request)
      tcp.write(
        "\{@proto.encode_seam_reply(@proto.Final(id, true, raw, ""))}\n",
      )
    }
    @proto.Llm(id, llm_request) =>
      llm_dispatch(service, tcp, id, llm_request)
    @proto.Decision(id, payload) =>
      decision_dispatch(service, tcp, id, payload)
  }
}

///|
async fn fs_seam_reply(
  service : Service,
  id : String,
  op : String,
  session_id : String,
  content : String,
) -> @proto.SeamReply {
  match op {
    "read" => {
      let text = service.session_read(session_id)
      @proto.Final(id, true, text, "")
    }
    "write" => {
      let ok = try {
        service.session_write(session_id, content)
        true
      } catch {
        _ => false
      }
      @proto.Final(id, ok, "", "session write failed")
    }
    "append" => {
      let ok = try {
        service.session_append(session_id, content)
        true
      } catch {
        _ => false
      }
      @proto.Final(id, ok, "", "session append failed")
    }
    "list" => {
      let ids = service.session_list()
      let items : Array[Json] = ids.map(fn(id_text) { Json::string(id_text) })
      @proto.Final(id, true, Json::array(items).stringify(), "")
    }
    "remove" => {
      let ok = try {
        service.session_remove(session_id)
        true
      } catch {
        _ => false
      }
      @proto.Final(id, ok, "", "session remove failed")
    }
    _ => @proto.Final(id, false, "", "unknown fs op: \{op}")
  }
}

///|
/// One LLM dispatch. The mock path mirrors the JS mock exactly: optional
/// `DODOBIT_MOCK_DELAY_MS` pause, then the cancel check (the SAB flag
/// semantics), then the burst answer as one Final reply (the worker feeds
/// nothing; the loop replays the array — the JS burst path).
async fn llm_dispatch(
  service : Service,
  tcp : @socket.Tcp,
  id : String,
  request : String,
) -> Unit {
  let delay_ms = mock_delay_ms()
  if delay_ms > 0 {
    @async.sleep(delay_ms)
  }
  let session = service.busy_session
  let cancelled = session != "" && service.cancelled.get(session) == Some(true)
  let mode = config_string(service, "mode").unwrap_or("mock")
  let records = if mode == "mock" {
    mock_llm_dispatch(request, cancelled)
  } else {
    // Real-provider dispatch lands with the openai seam milestone.
    error_envelope_str("provider mode \"\{mode}\" is not wired yet")
  }
  tcp.write("\{@proto.encode_seam_reply(@proto.Final(id, true, records, ""))}\n")
}

///|
fn error_envelope_str(message : String) -> String {
  let envelope : Map[String, Json] = Map::new()
  envelope["ok"] = Json::boolean(false)
  envelope["error"] = Json::string(message)
  Json::object(envelope).stringify()
}

///|
fn mock_delay_ms() -> Int {
  match @env.get_env_var("DODOBIT_MOCK_DELAY_MS") {
    Some(text) =>
      match parse_int_text(text) {
        Some(value) => value
        None => 0
      }
    None => 0
  }
}

///|
fn config_string(service : Service, key : String) -> String? {
  match service.config.val {
    Object(fields) =>
      match fields.get(key) {
        Some(String(text)) => Some(text)
        _ => None
      }
    _ => None
  }
}

///|
/// One decision request: register it, broadcast the WS frame, park until
/// the HTTP route (or a cancel) delivers the answer, then reply.
async fn decision_dispatch(
  service : Service,
  tcp : @socket.Tcp,
  id : String,
  payload : String,
) -> Unit {
  let parsed : Json = try {
    @json.parse(payload)
  } catch {
    _ => Json::null()
  }
  let kind = match parsed {
    Object(fields) =>
      match fields.get("kind") {
        Some(String(text)) => text
        _ => ""
      }
    _ => ""
  }
  let envelope_session = match parsed {
    Object(fields) =>
      match fields.get("sessionId") {
        Some(String(text)) => text
        _ => ""
      }
    _ => ""
  }
  let body = match parsed {
    Object(fields) => fields.get("body").unwrap_or(Json::null())
    _ => Json::null()
  }
  service.decision_seq = service.decision_seq + 1
  let decision_id = "d\{service.decision_seq}"
  let session = if envelope_session != "" {
    envelope_session
  } else {
    service.busy_session
  }
  let pending : PendingDecision = {
    id: decision_id,
    kind,
    session_id: session,
    body,
    answers: @async.Queue::Queue(kind=@aqueue.Unbounded),
  }
  service.decisions[decision_id] = pending
  service.bus.publish(
    Json::object({
      "type": Json::string("decision-request"),
      "id": Json::string(decision_id),
      "kind": Json::string(kind),
      "body": body,
    }),
  )
  let answer = pending.answers.get()
  let _ = service.decisions.remove(decision_id)
  service.delivered[decision_id] = true
  tcp.write(
    "\{@proto.encode_seam_reply(@proto.Final(id, true, answer.stringify(), ""))}\n",
  )
}

///|
/// Deliver a decision answer from the HTTP route. Returns false when the id
/// is stale (already delivered or unknown) — the route answers 410.
pub async fn deliver_decision(
  service : Service,
  id : String,
  answer : Json,
) -> Bool {
  match service.decisions.get(id) {
    Some(pending) => {
      let delivered = try {
        pending.answers.put(answer)
        true
      } catch {
        _ => false
      }
      delivered
    }
    None => false
  }
}

///|
/// Cancel a session: set the flag the LLM dispatch checks and unblock any
/// pending decision for that session with the cancel answer (the JS host
/// abandoned-decision semantics).
pub async fn cancel_session(service : Service, session_id : String) -> Unit {
  service.cancelled[session_id] = true
  let cancel_answer : Json = try {
    @json.parse("{\"action\":\"cancel\"}")
  } catch {
    _ => Json::null()
  }
  let stale : Array[String] = []
  for id, pending in service.decisions {
    if pending.session_id == session_id {
      let _ = try {
        pending.answers.put(cancel_answer)
        true
      } catch {
        _ => false
      }
      stale.push(id)
    }
  }
  for id in stale {
    let _ = service.decisions.remove(id)
    service.delivered[id] = true
  }
}

///|
pub fn clear_cancel(service : Service, session_id : String) -> Unit {
  let _ = service.cancelled.remove(session_id)
}
