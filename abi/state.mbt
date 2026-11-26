// Host process state: the whole dodobit-harness world behind the ABI surface.
// One module instance carries one host process; `abi_init` builds it and the
// remaining exports act on it.

///|
/// The cordis service tag. Mirrors the test `DriverService` wiring in
/// `agent-loop/agent_test.mbt` — the minimal two-service graph the loop
/// resolves.
priv enum HostService {
  Prompt(@system_prompt.SystemPrompt[HostService])
  Tools(@tools.ToolRuntime[HostService])
  Persist(@agent_loop.SessionPersistence)
  Questions(@interaction.UserQuestionService[HostService])
}

///|
/// Cumulative token usage for one session (the token-meter projection,
/// condensed: assistant/message events carry the authoritative usage).
priv struct SessionUsage {
  mut input : Int
  mut output : Int
}

///|
struct HostState {
  /// Every host crossing. `abi_init` supplies the real wasm imports; tests
  /// supply in-memory fakes (see `abi/host.mbt`).
  io : HostIo
  ctx : @cordis.Context[HostService]
  store : @session.SessionStore
  agents : @agent.AgentRegistry[HostService]
  prompt : @system_prompt.SystemPrompt[HostService]
  tools : @tools.ToolRuntime[HostService]
  projections : @session_projection.SessionProjectionRegistry[HostService]
  agent_loop : @agent_loop.AgentLoop[HostService]
  metas : Map[String, Json]
  mut order : Array[String]
  /// Event count per session, maintained by the store tap.
  counts : Map[String, Int]
  /// Last event time (ms) per session, maintained by the store tap.
  updated : Map[String, Int64]
  /// Last event seq written to the session's JSONL file. The tap owns all
  /// event-row writes (the loop's handle.append is a no-op) and this cursor
  /// keeps them idempotent.
  persisted_seq : Map[String, Int]
  /// Cumulative token usage per session, maintained by the store tap.
  usage : Map[String, SessionUsage]
  /// Background job registry (real processes live behind the host seams).
  jobs : @jobs.LocalJobRegistry[HostService]
  /// Skill registry (filesystem provider mounted by mount_skills).
  skills : @skill.SkillRegistry[HostService]
  /// Tool approval policy: "ask" | "never" (tools other than
  /// ask_user_question require a decision while "ask").
  approval_policy : Ref[String]
  /// Compaction trigger: estimated tokens at or above this compact the
  /// session (fallback when the route declares no context window).
  compaction_threshold : Ref[Int]
  /// Monotonic counter for compaction ids.
  compaction_seq : Ref[Int]
  /// Tombstones: deleted sessions stay in the store (no removal API) but
  /// vanish from listings and refuse every operation.
  deleted : Map[String, Bool]
  mut provider : String
  mut model : String
  mut next_number : Int
  /// Tool names exempt from the approval gate: the local pure reads plus
  /// every plugin tool the manifest declares `readOnly`. Per-instance, so a
  /// second harness in the same module inherits nothing from the first.
  readonly_tools : Array[String]
  /// Plugin-contributed tool names (mounted at build, for abi_status).
  plugin_tools : Array[String]
  /// Plugin-contributed prompt section entry ids (mounted at build).
  plugin_prompt_sections : Array[String]
  /// MCP proxy tool names in qualified form (mounted at build, for abi_status).
  mcp_tools : Array[String]
}

///|
let host_state : Ref[HostState?] = Ref(None)

///|
let host_message_counter : Ref[Int] = Ref(0)

///|
fn host_next_message_id() -> String {
  host_message_counter.val = host_message_counter.val + 1
  "m\{host_message_counter.val}"
}

///|
fn host_prompt_of(
  ctx : @cordis.Context[HostService],
) -> @system_prompt.SystemPrompt[HostService]? {
  @system_prompt.SystemPrompt::from_context(ctx, fn(service) {
    match service {
      Prompt(prompt) => Some(prompt)
      Tools(_) => None
      Persist(_) => None
      Questions(_) => None
    }
  })
}

///|
/// Build the state: context, the two services, store with an event tap that
/// forwards every durable event to the host, the registry with a notification
/// tap, and the loop dependencies shared by all sessions.
fn build_world(
  io : HostIo,
  provider : String,
  model : String,
  compaction_threshold : Int,
  plugins : Json,
  mcp : Json,
) -> HostState raise {
  let ctx : @cordis.Context[HostService] = @cordis.Context::new()
  let prompt = match @system_prompt.SystemPrompt::new(ctx) {
    Ok(prompt) => prompt
    Err(message) => fail("system prompt init failed: \{message}")
  }
  let _ = match prompt.register(fn(prompt) { Prompt(prompt) }) {
    Ok(unregister) => unregister
    Err(_) => fail("prompt register failed: service already provided")
  }
  let runtime = match
    @tools.ToolRuntime::new(ctx, host_prompt_of, approval_of=fn(service_ctx) {
      host_approval_of(io, service_ctx)
    }) {
    Ok(runtime) => runtime
    Err(message) => fail("tool runtime init failed: \{message}")
  }
  let _ = match runtime.register_service(fn(runtime) { Tools(runtime) }) {
    Ok(unregister) => unregister
    Err(_) => fail("tools register failed: service already provided")
  }
  let store = @session.SessionStore::new()
  let counts : Map[String, Int] = Map::new()
  let updated : Map[String, Int64] = Map::new()
  let persisted_seq : Map[String, Int] = Map::new()
  let usage : Map[String, SessionUsage] = Map::new()
  let _ = store.on_event(fn(session, event) {
    let id = session.id().value
    counts[id] = counts.get(id).unwrap_or(0) + 1
    updated[id] = event.time
    match event.data {
      @session.AssistantMessage(data) =>
        match data.usage {
          Some(token_usage) => {
            let entry = match usage.get(id) {
              Some(existing) => existing
              None => {
                let fresh : SessionUsage = { input: 0, output: 0, }
                usage[id] = fresh
                fresh
              }
            }
            entry.input = entry.input + token_usage.input_tokens
            entry.output = entry.output + token_usage.output_tokens
          }
          None => ()
        }
      _ => ()
    }
    let seq = event.seq.value
    if seq > persisted_seq.get(id).unwrap_or(-1) {
      persisted_seq[id] = seq
      (io.append_session_file)(
        id,
        @session.event_to_json(event).stringify() + "\n",
      )
    }
    emit_session_event(io, id, event)
  })
  let agents = @agent.AgentRegistry::new(ctx)
  let _ = agents.on_notification(
    fn(agent, notification) {
      emit_agent_notification(io, agent.id().value, notification)
      Ok(())
    },
    ctx,
  )
  let projections = @session_projection.SessionProjectionRegistry::new(
    ctx, store,
  )
  let _ = projections.register(@agent_loop.inbox_projection_definition())
  // Admission reads the committed `systemSections` projection; without this
  // registration an assembly with a Session cannot derive its system updates.
  let _ = match prompt.register_admission(projections) {
    Ok(handle) => handle
    Err(message) =>
      fail("system prompt admission registration failed: \{message}")
  }
  // Mount the JSONL persistence backend before the loop reads it: every
  // lifecycle (create/resume) resolves `sessionPersistence` at call time.
  let persistence = host_persistence(io)
  let _ = match
    ctx.provide(@agent_loop.session_persistence_service, Persist(persistence)) {
    Ok(unregister) => unregister
    Err(_) => fail("persistence register failed: service already provided")
  }
  // The job registry needs agents + store + ctx, all available as locals.
  let jobs = @jobs.LocalJobRegistry::new(agents~, sessions=store)
  let _ = jobs.attach_controller("dodobit-host", ctx)
  let skills = match @skill.SkillRegistry::new(ctx) {
    Ok(registry) => registry
    Err(message) => fail("skill registry init failed: \{message}")
  }
  let deps : @agent_loop.AgentLoopDeps[HostService] = {
    llm: host_llm_seam(io),
    agents,
    system_prompt: prompt,
    projections,
    store,
    tools: runtime,
    persistence: fn(service) {
      match service {
        Persist(backend) => Some(backend)
        _ => None
      }
    },
    identities: fn(_service) { None },
  }
  let loop_service = @agent_loop.AgentLoop::new(ctx, deps)
  loop_service.set_warning_sink(fn(message) { emit_warning(io, message) })
  let approval_policy : Ref[String] = Ref("ask")
  let state : HostState = {
    io,
    ctx,
    store,
    agents,
    prompt,
    tools: runtime,
    projections,
    agent_loop: loop_service,
    metas: Map::new(),
    order: [],
    counts,
    updated,
    persisted_seq,
    usage,
    jobs,
    skills,
    deleted: Map::new(),
    approval_policy,
    compaction_threshold: Ref(compaction_threshold),
    compaction_seq: Ref(1),
    provider,
    model,
    next_number: 1,
    readonly_tools: local_readonly_tools.copy(),
    plugin_tools: Array::new(),
    plugin_prompt_sections: Array::new(),
    mcp_tools: Array::new(),
  }
  mount_interaction(state)
  mount_local_tools(state)
  mount_jobs(state)
  mount_skills(state)
  mount_subagent(state)
  mount_ptc(state)
  mount_plugins(state, plugins)
  mount_mcp(state, mcp)
  state
}

///|
/// Rebuild every stored session after a host restart: resume each JSONL file
/// through the loop, rebuild the meta (cwd from the stored header, title from
/// the last `session/title` event or the first user message), and keep the
/// id counter clear of restored ids. Never raises: a broken file surfaces as
/// a warning and is skipped.
fn host_restore_sessions(state : HostState) -> Unit {
  let raw = (state.io.list_session_ids)("")
  let parsed : Json = @json.parse(raw) catch { _ => Json::array([]) }
  let ids : Array[String] = match parsed {
    Array(items) => {
      let collected : Array[String] = []
      for item in items {
        match item {
          String(id) => collected.push(id)
          _ => ()
        }
      }
      collected
    }
    _ => []
  }
  let restored : Array[(Int64, String)] = []
  for id in ids {
    try {
      // Seed the write cursor from the stored file first, so events the loop
      // appends around resume publication (end-seed, interrupted-turn
      // closers — appended before the session is entered and thus invisible
      // to the store tap) flush idempotently below.
      let mut cursor = -1
      match stored_events(state.io, id).last() {
        Some(event) => cursor = event.seq.value
        None => ()
      }
      state.persisted_seq[id] = cursor
      let options : @agent.AgentOptions = {
        ..@agent.AgentOptions::none(),
        provider: Some(state.provider),
        model: Some(state.model),
      }
      let handle = state.agent_loop.resume_agent(state.ctx, {
        ..@agent.ResumeAgentOptions::of(@session.session_id(id)),
        agent_options: Some(options),
      })
      let agent = handle.agent
      let events = agent.session().snapshot_events()
      for event in events {
        let seq = event.seq.value
        if seq > state.persisted_seq.get(id).unwrap_or(-1) {
          state.persisted_seq[id] = seq
          (state.io.append_session_file)(
            id,
            @session.event_to_json(event).stringify() + "\n",
          )
        }
      }
      state.counts[id] = events.length()
      match events.last() {
        Some(event) => state.updated[id] = event.time
        None => ()
      }
      // Recompute the token meter from the restored log.
      let restored_usage : SessionUsage = { input: 0, output: 0, }
      for event in events {
        match event.data {
          @session.AssistantMessage(data) =>
            match data.usage {
              Some(token_usage) => {
                restored_usage.input = restored_usage.input +
                  token_usage.input_tokens
                restored_usage.output = restored_usage.output +
                  token_usage.output_tokens
              }
              None => ()
            }
          _ => ()
        }
      }
      state.usage[id] = restored_usage
      let title = match title_from_events(events) {
        Some(title) => title
        None => ""
      }
      let meta : Map[String, Json] = Map::new()
      meta["id"] = Json::string(id)
      let header = agent.session().header
      match header.cwd {
        Some(cwd) => meta["cwd"] = Json::string(cwd)
        None => meta["cwd"] = Json::string("")
      }
      meta["createdAt"] = Json::number(header.created_at.to_double())
      restored.push((header.created_at, id))
      if title != "" {
        meta["title"] = Json::string(title)
      }
      state.metas[id] = Json::object(meta)
      let number = try {
        match @json.parse(id[1:].to_string()) {
          Number(n, ..) => n.to_int()
          _ => 0
        }
      } catch {
        _ => 0
      }
      if number >= state.next_number {
        state.next_number = number + 1
      }
    } catch {
      error =>
        emit_warning(
          state.io,
          "restore session \{id} failed: \{@llm.error_chain(error)}",
        )
    }
  }
  restored.sort_by(fn(a, b) { a.0.compare(b.0) })
  for _, entry in restored {
    state.order.push(entry.1)
  }
}

///|
/// The display title from an event log: the last `session/title` extension
/// event wins, otherwise the first user message's text.
fn title_from_events(events : Array[@session.SessionEvent]) -> String? {
  let mut title : String? = None
  for event in events {
    if event.event_type() == "session/title" {
      match event.data {
        @session.Extension(_, data) =>
          match field_string(data, "title") {
            Some(value) => title = Some(value)
            None => ()
          }
        _ => ()
      }
    }
  }
  match title {
    Some(_) => title
    None => {
      for event in events {
        if event.event_type() == "user/message" {
          match event.data {
            @session.UserMessage(message) =>
              return Some(message_text_of(message))
            _ => ()
          }
        }
      }
      None
    }
  }
}

///|
fn message_text_of(message : @llm.Message) -> String {
  let parts : Array[String] = []
  for block in message.content {
    match block {
      @llm.Text(text) => parts.push(text.text)
      _ => ()
    }
  }
  parts.join("")
}

///|
fn[T] fail(message : String) -> T raise {
  raise Failure(message)
}

///|
fn require_state() -> HostState raise {
  match host_state.val {
    Some(state) => state
    None => fail("harness not initialized; call abi_init first")
  }
}

///|
fn ok_json(payload : Json) -> String {
  Json::object({ "ok": Json::boolean(true), "data": payload }).stringify()
}

///|
fn error_json(message : String) -> String {
  Json::object({ "ok": Json::boolean(false), "error": Json::string(message) }).stringify()
}

///|
fn emit_session_event(
  io : HostIo,
  session_id : String,
  event : @session.SessionEvent,
) -> Unit {
  (io.emit)(
    Json::object({
      "type": Json::string("session-event"),
      "sessionId": Json::string(session_id),
      "event": @session.event_to_json(event),
    }).stringify(),
  )
}

///|
fn emit_agent_notification(
  io : HostIo,
  session_id : String,
  notification : @agent.AgentNotification,
) -> Unit {
  let payload : Json = match notification {
    @agent.Disposed => Json::object({ "name": Json::string("disposed") })
    @agent.Status(status) =>
      Json::object({
        "name": Json::string("status"),
        "status": Json::string(status.label()),
      })
    @agent.InboxInserted(message) =>
      Json::object({
        "name": Json::string("inbox-inserted"),
        "message": @llm.message_to_json(message),
      })
    @agent.InboxClaimed(message, count) =>
      Json::object({
        "name": Json::string("inbox-claimed"),
        "count": Json::number(count.to_double()),
        "message": @llm.message_to_json(message),
      })
    @agent.InboxDiscarded(message) =>
      Json::object({
        "name": Json::string("inbox-discarded"),
        "message": @llm.message_to_json(message),
      })
    @agent.AssistantStream(frame) =>
      Json::object({
        "name": Json::string("assistant-stream"),
        "frame": stream_frame_to_json(frame),
      })
    @agent.Error(turn, step, text) =>
      Json::object({
        "name": Json::string("error"),
        "turn": Json::number(turn.to_double()),
        "step": Json::number(step.to_double()),
        "text": Json::string(text),
      })
  }
  (io.emit)(
    Json::object({
      "type": Json::string("agent-notification"),
      "sessionId": Json::string(session_id),
      "notification": payload,
    }).stringify(),
  )
}

///|
fn emit_warning(io : HostIo, message : String) -> Unit {
  (io.emit)(
    Json::object({
      "type": Json::string("warning"),
      "text": Json::string(message),
    }).stringify(),
  )
}
