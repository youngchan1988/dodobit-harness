// The exported ABI surface. Every export takes and returns JSON strings and
// never raises: failures come back as `{"ok": false, "error": "..."}`.
//
// `abi_init` (the wasm entry over the host imports) lives in `host_wasm.mbt`,
// wasm backends only. Native embedders call `abi_init_with_io`.

///|
/// Initialize the harness world with a caller-supplied seam record. The
/// native service's worker process embeds the ABI this way: it builds a
/// `HostIo` whose crossings forward to the host process over a socket, then
/// calls this with the same config JSON `abi_init` takes.
pub fn abi_init_with_io(io : HostIo, config : String) -> String {
  match host_state.val {
    Some(_) => error_json("harness already initialized")
    None =>
      try {
        let (provider, model, compaction_threshold, plugins, mcp) = parse_config(
          config,
        )
        let state = build_world(
          io,
          provider,
          model,
          compaction_threshold,
          plugins,
          mcp,
        )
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
fn parse_config(config : String) -> (String, String, Int, Json, Json) raise {
  let value = @json.parse(config)
  let provider = field_string(value, "provider").unwrap_or("default")
  let model = field_string(value, "model").unwrap_or("default")
  // The 一期 requirement: compact once the context reaches 300k tokens.
  let threshold = match field(value, "compactionThreshold") {
    Some(Number(n, ..)) => n.to_int()
    _ => 300_000
  }
  let effective = if threshold < 100 { 100 } else { threshold }
  // Optional plugin runtime manifest (an array; absent = no plugins).
  let plugins = match field(value, "plugins") {
    Some(Array(items)) => Json::array(items)
    _ => Json::array([])
  }
  // Optional MCP proxy-tool manifest (ready servers only; absent = none).
  let mcp = match field(value, "mcp") {
    Some(Array(items)) => Json::array(items)
    _ => Json::array([])
  }
  (provider, model, effective, plugins, mcp)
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
      Some(meta) =>
        state.agent_loop.create(@session.session_id(id), options~, meta~)
      None => state.agent_loop.create(@session.session_id(id), options~)
    }
    state.metas[id] = Json::object({
      "id": Json::string(id),
      "cwd": Json::string(cwd),
      "createdAt": Json::number((state.io.now_ms)().to_double()),
    })
    state.order.push(id)
    ok_json(
      Json::object({
        "sessionId": Json::string(id),
        "createdAt": Json::number((state.io.now_ms)().to_double()),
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
    state.agents.with_initiator(agent, fn() {
      (agent.driver().followup)(message)
    })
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
          fields["events"] = Json::number(
            state.counts.get(id).unwrap_or(0).to_double(),
          )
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
        agent
        .session()
        .snapshot_events()
        .map(fn(event) { @session.event_to_json(event) }),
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
    let (provider, model, _threshold, _plugins, _mcp) = parse_config(config)
    state.provider = provider
    state.model = model
    ok_json(
      Json::object({
        "provider": Json::string(provider),
        "model": Json::string(model),
      }),
    )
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
    let _ = agent
      .session()
      .append(
        @session.Extension(
          "session/title",
          Json::object({ "title": Json::string(title) }),
        ),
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
      (state.io.remove_session_file)(session_id)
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
      ok_json(
        Json::object({
          "deleted": Json::boolean(true),
          "sessionId": Json::string(session_id),
        }),
      )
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
    Some(state) => ok_json(status_payload(state))
    None => error_json("harness not initialized")
  }
}

///|
/// The diagnostics snapshot: what `abi_init` mounted and what the host sees.
/// `pluginTools` / `pluginPromptSections` / `mcpTools` are the manifest
/// contributions that registered successfully, in manifest order.
fn status_payload(state : HostState) -> Json {
  Json::object({
    "initialized": Json::boolean(true),
    "sessions": Json::number(state.order.length().to_double()),
    "provider": Json::string(state.provider),
    "model": Json::string(state.model),
    "pluginTools": Json::array(
      state.plugin_tools.map(fn(name) { Json::string(name) }),
    ),
    "pluginPromptSections": Json::array(
      state.plugin_prompt_sections.map(fn(id) { Json::string(id) }),
    ),
    "mcpTools": Json::array(
      state.mcp_tools.map(fn(name) { Json::string(name) }),
    ),
  })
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

///|
/// dsh `increaseForkTitle`: a title already ending in an ASCII or full-width
/// "(n)" counter bumps the counter; anything else (including a bare title)
/// appends " (1)".
fn increase_fork_title(title : String) -> String {
  let trimmed = title.trim().to_string()
  if trimmed == "" {
    return ""
  }
  let mut open = -1
  let mut close = -1
  let mut index = 0
  for ch in trimmed {
    if ch == '(' || ch == '（' {
      open = index
    } else if (ch == ')' || ch == '）') && open >= 0 && close < 0 {
      close = index
    }
    index += 1
  }
  if open >= 0 && close > open + 1 {
    let mut digits = true
    let mut value = 0
    let mut inner = 0
    for ch in trimmed {
      if inner > open && inner < close {
        if ch >= '0' && ch <= '9' {
          value = value * 10 + (ch.to_int() - 48)
        } else {
          digits = false
        }
      }
      inner += 1
    }
    if digits && value > 0 {
      let head = StringBuilder::new()
      let mut position = 0
      for ch in trimmed {
        if position < open {
          head.write_char(ch)
        }
        position += 1
      }
      let head_text = head.to_string().trim().to_string()
      if head_text != "" {
        return "\{head_text} (\{value + 1})"
      }
    }
  }
  "\{trimmed} (1)"
}

///|
/// Latest completed turn: the index of the last `turn/end` event, or None
/// when the log holds no finished turn (dsh disables forking such sessions).
fn last_turn_end_index(events : Array[@session.SessionEvent]) -> Int? {
  let mut found : Int? = None
  let mut index = 0
  for event in events {
    match event.data {
      @session.TurnEnd(_) => found = Some(index)
      _ => ()
    }
    index += 1
  }
  found
}

///|
/// The prefix a fork copies, resolved once so the boundary rules are testable
/// without a live store: an empty boundary runs through the latest completed
/// turn (a session with none cannot fork), a numeric boundary is the
/// inclusive event seq, anything else is rejected.
priv struct ForkPlan {
  cut : Int
  offset : @session.SessionLogOffset
  seed : Array[@session.SessionEvent]
}

///|
fn fork_plan(
  events : Array[@session.SessionEvent],
  boundary : String,
) -> ForkPlan raise {
  let requested : Json? = if boundary.trim() == "" {
    None
  } else {
    Some(@json.parse(boundary))
  }
  let cut : Int = match requested {
    None =>
      match last_turn_end_index(events) {
        Some(index) => index + 1
        None =>
          fail("session/fork-unavailable: the session has no completed turn")
      }
    Some(Number(n, ..)) => {
      let value = n.to_int()
      if value < 0 || value >= events.length() {
        fail("fork boundary out of range: \{value} of \{events.length()}")
      }
      value + 1
    }
    Some(_) => fail("fork boundary must be a number or null")
  }
  let offset = match @session.session_log_offset(cut) {
    Ok(value) => value
    Err(message) => fail(message)
  }
  let seed : Array[@session.SessionEvent] = []
  for index in 0..<cut {
    seed.push(events[index])
  }
  { cut, offset, seed, }
}

///|
/// The event rows a fork writes itself: every construction-time event above
/// the store tap's cursor (the whole seed when the tap has written nothing
/// yet), one line each, in seq order. Returns the advanced cursor with the
/// rows, so a row the tap already wrote is skipped and the file stays one
/// contiguous log.
fn fork_rows(
  events : Array[@session.SessionEvent],
  persisted : Int,
) -> (Array[String], Int) {
  let rows : Array[String] = []
  let mut cursor = persisted
  for event in events {
    let seq = event.seq.value
    if seq > cursor {
      cursor = seq
      rows.push(@session.event_to_json(event).stringify() + "\n")
    }
  }
  (rows, cursor)
}

///|
/// The child's display title: the dsh increment rule over the source title,
/// which prefers the explicit meta title (rename) and falls back to the
/// log-derived one — dodobit auto-titles only via restore, so a never-renamed
/// source still has a display title.
fn fork_title(
  meta_title : String,
  events : Array[@session.SessionEvent],
) -> String {
  let source_title = if meta_title != "" {
    meta_title
  } else {
    title_from_events(events).unwrap_or("")
  }
  increase_fork_title(source_title)
}

///|
/// Fork one session (dsh session/fork): copy the inclusive prefix of the
/// source log into a fresh child session. Without an explicit boundary the
/// prefix runs through the latest completed turn; a numeric boundary is the
/// inclusive event seq. The child inherits the source cwd and starts as a
/// blank agent whose history is the copied seed; its title applies the dsh
/// increment rule. Returns `{"ok": true, "data": {sessionId, title,
/// forkedFrom, inheritedEvents}}`.
///
/// Persistence note: the seed events are construction-time and invisible to
/// the store tap (which owns every JSONL row write), so the fork writes the
/// seed rows itself, keyed by the same `persisted_seq` cursor restore uses —
/// the file keeps one contiguous log the resume path reads straight back.
pub fn abi_fork_session(source_id : String, boundary : String) -> String {
  try {
    let state = require_state()
    let source = require_agent(state, source_id)
    let events = source.session().snapshot_events()
    let plan = fork_plan(events, boundary)
    let cut = plan.cut
    let seed = plan.seed
    let offset = plan.offset
    let options : @agent.AgentOptions = {
      ..@agent.AgentOptions::none(),
      provider: Some(state.provider),
      model: Some(state.model),
    }
    let child_id = "s\{state.next_number}"
    state.next_number = state.next_number + 1
    let meta : @session.SessionMetaOptions = {
      cwd: source.session().header.cwd,
      parent_session: None,
      created_at: None,
      is_seeded: Some(true),
      origin: None,
      delegation_depth: None,
      agent_preset: None,
    }
    // The tap cursor must exist before the child can emit anything: any
    // post-enter event during publication is written exactly once, and the
    // seed rows below are appended by this function (not the tap).
    state.persisted_seq[child_id] = -1
    let handle = state.agent_loop.create_agent(state.ctx, {
      ..@agent.CreateAgentOptions::of(@session.session_id(child_id)),
      seed: Some(seed),
      inherited_event_count: Some(offset),
      meta: Some(meta),
      agent_options: Some(options),
    })
    let child = handle.agent
    // Write out every event the tap cannot see (the whole construction-time
    // log: the seed plus any synthetic publication closers), in seq order.
    let child_events = child.session().snapshot_events()
    let (rows, persisted) = fork_rows(child_events, -1)
    for row in rows {
      (state.io.append_session_file)(child_id, row)
    }
    state.persisted_seq[child_id] = persisted
    state.counts[child_id] = child_events.length()
    match child_events.last() {
      Some(event) => state.updated[child_id] = event.time
      None => state.updated[child_id] = (state.io.now_ms)()
    }
    // Recompute the token meter from the inherited prefix.
    let forked_usage : SessionUsage = { input: 0, output: 0, }
    for event in child_events {
      match event.data {
        @session.AssistantMessage(data) =>
          match data.usage {
            Some(token_usage) => {
              forked_usage.input = forked_usage.input + token_usage.input_tokens
              forked_usage.output = forked_usage.output +
                token_usage.output_tokens
            }
            None => ()
          }
        _ => ()
      }
    }
    state.usage[child_id] = forked_usage
    // dsh forkSession(increaseTitle: true): the child title increments the
    // source title; a `session/title` extension event persists it. The source
    // title prefers the meta (explicit rename), else the log-derived one —
    // dodobit auto-titles only via restore, so a never-renamed source still
    // has a display title.
    let source_title = match state.metas.get(source_id) {
      Some(meta) => field_string(meta, "title").unwrap_or("")
      None => ""
    }
    let title = fork_title(source_title, events)
    if title != "" {
      let _ = child
        .session()
        .append(
          @session.Extension(
            "session/title",
            Json::object({ "title": Json::string(title) }),
          ),
        )
    }
    let child_meta : Map[String, Json] = Map::new()
    child_meta["id"] = Json::string(child_id)
    match child.session().header.cwd {
      Some(cwd) => child_meta["cwd"] = Json::string(cwd)
      None => child_meta["cwd"] = Json::string("")
    }
    child_meta["createdAt"] = Json::number((state.io.now_ms)().to_double())
    child_meta["title"] = Json::string(title)
    child_meta["forkedFrom"] = Json::string(source_id)
    state.metas[child_id] = Json::object(child_meta)
    state.order.push(child_id)
    ok_json(
      Json::object({
        "sessionId": Json::string(child_id),
        "title": Json::string(title),
        "forkedFrom": Json::string(source_id),
        "inheritedEvents": Json::number(cut.to_double()),
      }),
    )
  } catch {
    error => error_json(@llm.error_chain(error))
  }
}
