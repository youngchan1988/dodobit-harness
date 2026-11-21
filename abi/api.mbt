// The exported ABI surface. Every export takes and returns JSON strings and
// never raises: failures come back as `{"ok": false, "error": "..."}`.

///|
/// Initialize the harness world. `config`:
/// `{"provider": string, "model": string}` — the route every session's loop
/// proposes; the host's `llm_request` decides the actual network shape.
/// Stored sessions on the host's side are restored before this returns.
pub fn abi_init(config : String) -> String {
  match host_state.val {
    Some(_) => error_json("harness already initialized")
    None =>
      try {
        let (provider, model, compaction_threshold) = parse_config(config)
        let state = host_build(provider, model, compaction_threshold)
        host_state.val = Some(state)
        host_restore_sessions(state)
        ok_json(
          Json::object({
            "provider": Json::string(state.provider),
            "model": Json::string(state.model),
            "restored": Json::number(state.order.length().to_double()),
          }),
        )
      } catch {
        error => error_json(@llm.error_chain(error))
      }
  }
}

///|
fn parse_config(config : String) -> (String, String, Int) raise {
  let value = @json.parse(config)
  let provider = field_string(value, "provider").unwrap_or("default")
  let model = field_string(value, "model").unwrap_or("default")
  // The 一期 requirement: compact once the context reaches 300k tokens.
  let threshold = match field(value, "compactionThreshold") {
    Some(Number(n, ..)) => n.to_int()
    _ => 300_000
  }
  let effective = if threshold < 100 { 100 } else { threshold }
  (provider, model, effective)
}

///|
/// Open a session and its agent through the loop (which also takes the
/// persistence write handle). `cwd` is advisory (stored in the session header
/// when non-empty).
pub fn abi_create_session(cwd : String) -> String {
  try {
    let state = require_state()
    let number = state.next_number
    state.next_number = number + 1
    let id = "s\{number}"
    let options : @agent.AgentOptions = {
      ..@agent.AgentOptions::none(),
      provider: Some(state.provider),
      model: Some(state.model),
    }
    let meta : @session.SessionMetaOptions? = if cwd == "" {
      None
    } else {
      Some({
        cwd: Some(cwd),
        parent_session: None,
        created_at: None,
        is_seeded: None,
        origin: None,
        delegation_depth: None,
        agent_preset: None,
      })
    }
    let agent = match meta {
      Some(meta) => state.agent_loop.create(@session.session_id(id), options~, meta~)
      None => state.agent_loop.create(@session.session_id(id), options~)
    }
    state.metas[id] = Json::object({
      "id": Json::string(id),
      "cwd": Json::string(cwd),
      "createdAt": Json::number(host_now_ms().to_double()),
    })
    state.order.push(id)
    ok_json(
      Json::object({
        "sessionId": Json::string(id),
        "createdAt": Json::number(host_now_ms().to_double()),
      }),
    )
  } catch {
    error => error_json(@llm.error_chain(error))
  }
}

///|
/// Submit one user message and run the turn to completion. Session events and
/// agent notifications stream to the host through `emit` during the call; the
/// returned JSON settles after `turn/end`.
pub fn abi_send_message(session_id : String, text : String) -> String {
  try {
    let state = require_state()
    let agent = require_agent(state, session_id)
    // User skill invocation pre-step: a leading `/name` queues the skill's
    // rendered body as developer instructions for this turn (dsh host
    // pre-step); the text itself goes through unchanged.
    skill_ui_inject_pre_step(state, agent, session_id, text)
    let message = @llm.create_user_message(
      id=@llm.message_id(host_next_message_id()),
      content=[@llm.Text({ text })],
      source=@llm.User,
    )
    state.agents.with_initiator(agent, fn() { (agent.driver().followup)(message) })
    // Post-turn auto compaction: fail-open (warn only), reference posture.
    maybe_auto_compact(state, agent)
    match state.metas.get(session_id) {
      Some(meta) =>
        match field(meta, "title") {
          Some(String(existing)) =>
            if existing == "" {
              state.metas[session_id] = with_title(meta, text)
            }
          _ => ()
        }
      None => ()
    }
    ok_json(Json::object({ "status": Json::string(agent.status().label()) }))
  } catch {
    error => error_json(@llm.error_chain(error))
  }
}

///|
fn with_title(meta : Json, title : String) -> Json {
  let entries : Array[(String, Json)] = []
  match meta {
    Object(fields) =>
      for key, value in fields {
        if key != "title" {
          entries.push((key, value))
        }
      }
    _ => ()
  }
  let map : Map[String, Json] = Map::from_array(entries)
  map["title"] = Json::string(title)
  Json::object(map)
}

///|
/// Session metadata, oldest first. Deleted sessions are filtered out; each
/// entry carries the meta (id/cwd/createdAt/title) plus live updatedAt and
/// event count from the store tap.
pub fn abi_list_sessions(_unused : String) -> String {
  try {
    let state = require_state()
    let items : Array[Json] = []
    for id in state.order {
      if state.deleted.get(id).unwrap_or(false) {
        continue
      }
      match state.metas.get(id) {
        Some(meta) => {
          let fields : Map[String, Json] = Map::new()
          match meta {
            Object(entries) =>
              for key, value in entries {
                fields[key] = value
              }
            _ => ()
          }
          fields["updatedAt"] = match state.updated.get(id) {
            Some(time) => Json::number(time.to_double())
            None => fields.get("createdAt").unwrap_or(Json::number(0.0))
          }
          fields["events"] = Json::number(state.counts.get(id).unwrap_or(0).to_double())
          match state.usage.get(id) {
            Some(entry) =>
              fields["usage"] = Json::object({
                "inputTokens": Json::number(entry.input.to_double()),
                "outputTokens": Json::number(entry.output.to_double()),
              })
            None => ()
          }
          items.push(Json::object(fields))
        }
        None => ()
      }
    }
    ok_json(Json::array(items))
  } catch {
    error => error_json(@llm.error_chain(error))
  }
}

///|
/// The full event log of one session, in log order.
pub fn abi_get_session(session_id : String) -> String {
  try {
    let state = require_state()
    let agent = require_agent(state, session_id)
    ok_json(
      Json::array(
        agent.session().snapshot_events().map(fn(event) {
          @session.event_to_json(event)
        }),
      ),
    )
  } catch {
    error => error_json(@llm.error_chain(error))
  }
}

///|
/// Resolve one live agent, refusing tombstoned and unknown sessions.
fn require_agent(
  state : HostState,
  session_id : String,
) -> @agent.Agent[HostService] raise {
  if state.deleted.get(session_id).unwrap_or(false) {
    fail("unknown session: \{session_id}")
  }
  match state.agents.get(@session.session_id(session_id)) {
    Some(agent) => agent
    None => fail("unknown session: \{session_id}")
  }
}

///|
/// Swap the model route for future turns.
pub fn abi_set_llm_config(config : String) -> String {
  try {
    let state = require_state()
    let (provider, model, _threshold) = parse_config(config)
    state.provider = provider
    state.model = model
    ok_json(Json::object({ "provider": Json::string(provider), "model": Json::string(model) }))
  } catch {
    error => error_json(@llm.error_chain(error))
  }
}

///|
/// Rename one session: appends a `session/title` extension event to the log
/// (so the title survives persistence) and updates the in-memory meta.
pub fn abi_rename_session(session_id : String, title : String) -> String {
  try {
    let state = require_state()
    let agent = require_agent(state, session_id)
    let _ = agent.session().append(
      @session.Extension("session/title", Json::object({ "title": Json::string(title) })),
    )
    match state.metas.get(session_id) {
      Some(meta) => state.metas[session_id] = with_title(meta, title)
      None => ()
    }
    ok_json(
      Json::object({
        "sessionId": Json::string(session_id),
        "title": Json::string(title),
      }),
    )
  } catch {
    error => error_json(@llm.error_chain(error))
  }
}

///|
/// Delete one session. The library store has no removal API, so the session
/// is tombstoned: it disappears from listings and every operation on it
/// reports unknown session. The host removes any persisted log on its side.
pub fn abi_delete_session(session_id : String) -> String {
  try {
    let state = require_state()
    if state.metas.get(session_id) is Some(_) {
      // Remove the stored log first: file removal is the durable delete.
      host_remove_session_file(session_id)
      state.metas.remove(session_id)
      state.usage.remove(session_id)
      state.deleted[session_id] = true
      let remaining : Array[String] = []
      for id in state.order {
        if id != session_id {
          remaining.push(id)
        }
      }
      state.order = remaining
      ok_json(Json::object({ "deleted": Json::boolean(true), "sessionId": Json::string(session_id) }))
    } else {
      error_json("unknown session: \{session_id}")
    }
  } catch {
    error => error_json(@llm.error_chain(error))
  }
}

///|
/// Set the tool approval policy: `{"policy": "ask" | "never"}`. While "ask",
/// every tool call except ask_user_question raises a UI decision request.
pub fn abi_set_approval_policy(config : String) -> String {
  try {
    let state = require_state()
    let value = @json.parse(config)
    let policy = field_string(value, "policy").unwrap_or("ask")
    match policy {
      "ask" | "never" => {
        state.approval_policy.val = policy
        ok_json(Json::object({ "policy": Json::string(policy) }))
      }
      _ => error_json("unknown policy: \{policy}")
    }
  } catch {
    error => error_json(@llm.error_chain(error))
  }
}

///|
/// Diagnostics snapshot.
pub fn abi_status(_unused : String) -> String {
  match host_state.val {
    Some(state) =>
      ok_json(
        Json::object({
          "initialized": Json::boolean(true),
          "sessions": Json::number(state.order.length().to_double()),
          "provider": Json::string(state.provider),
          "model": Json::string(state.model),
        }),
      )
    None => error_json("harness not initialized")
  }
}

///|
/// Live-feed one chunk record into the attempt the loop is currently filling.
///
/// The host calls this from inside its `llm_request` import while a real
/// network stream is producing deltas: each record applies immediately and the
/// resulting `assistant-stream` notification leaves through `host_emit`, so
/// the UI sees the response as it arrives instead of in one burst when the
/// import finally returns. Wire record = the same `{"t": kind, "i": index,
/// ...}` vocabulary the import returns (see `llm_seam.mbt`). Answers
/// `{"ok": true, "fed": bool}` — `fed: false` means nothing was applied (no
/// live attempt, e.g. compaction dispatches) and the host must rely on the
/// returned array, which the seam then hands back unfiltered.
pub fn abi_llm_stream_feed(record : String) -> String {
  match host_state.val {
    Some(_) =>
      try {
        let parsed = @json.parse(record)
        let applied = match decode_chunk(parsed) {
          Some(chunk) => @agent_loop.live_attempt_push(chunk)
          None => false
        }
        ok_json(Json::object({ "fed": Json::boolean(applied) }))
      } catch {
        error => error_json(@llm.error_chain(error))
      }
    None => error_json("harness not initialized")
  }
}

