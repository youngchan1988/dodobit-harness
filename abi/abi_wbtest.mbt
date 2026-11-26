// Whitebox coverage for the host-integration surface: the manifest mounts
// (plugins, MCP proxies), the fork path, and the JSONL persistence header.
//
// The wasm imports never resolve outside the embedding host module, so every
// test boots the world through `build_world` with a `HostIo` fake (see
// `host.mbt`): files are a Map, emissions an Array, and the two host
// faults (exec / decision) are canned answers. Nothing here touches a real
// import, which is also why these tests can run under plain `moon test`.

///|
priv struct FakeHost {
  files : Map[String, String]
  emitted : Array[String]
  execs : Array[String]
  now : Ref[Int64]
  /// The answer `host_exec` gives to every non-`skill_roots` request.
  exec_answer : Ref[String?]
}

///|
fn FakeHost::new() -> FakeHost {
  {
    files: Map([]),
    emitted: [],
    execs: [],
    now: Ref(1000L),
    exec_answer: Ref(None),
  }
}

///|
fn FakeHost::io(self : FakeHost) -> HostIo {
  {
    emit: fn(json) { self.emitted.push(json) },
    llm_request: fn(_request) { "[]" },
    now_ms: fn() {
      self.now.val = self.now.val + 1L
      self.now.val
    },
    read_session_file: fn(id) { self.files.get(id).unwrap_or("") },
    write_session_file: fn(id, content) { self.files[id] = content },
    append_session_file: fn(id, content) {
      self.files[id] = self.files.get(id).unwrap_or("") + content
    },
    list_session_ids: fn(_unused) {
      let ids : Array[String] = []
      for id, _content in self.files {
        ids.push(id)
      }
      ids.sort_by(fn(a, b) { a.compare(b) })
      Json::array(ids.map(fn(id) { Json::string(id) })).stringify()
    },
    remove_session_file: fn(id) { self.files.remove(id) },
    decision_request: fn(_json) { "{\"action\":\"allow\"}" },
    exec: fn(request) {
      match parse_json(request) {
        Some(Object(fields)) =>
          match fields.get("op") {
            // The mount always asks for the skill roots.
            Some(String("skill_roots")) =>
              "{\"ok\":true,\"data\":{\"roots\":[]}}"
            _ => {
              self.execs.push(request)
              match self.exec_answer.val {
                Some(answer) => answer
                None => "{\"ok\":true,\"data\":{}}"
              }
            }
          }
        _ => "{\"ok\":true,\"data\":{}}"
      }
    },
  }
}

///|
/// Parse, or `None` when the text is not JSON: a fake host never raises.
fn parse_json(raw : String) -> Json? {
  Some(@json.parse(raw)) catch {
    _ => None
  }
}

///|
/// Boot the world exactly as `abi_init` does, minus `host_io_real()`.
fn boot(fake : FakeHost, config : String) -> Unit raise {
  let (provider, model, threshold, plugins, mcp) = parse_config(config)
  host_state.val = None
  let state = build_world(fake.io(), provider, model, threshold, plugins, mcp)
  host_state.val = Some(state)
}

///|
/// Boot, then rebuild every stored session (the `abi_init` restore path).
fn boot_restored(fake : FakeHost, config : String) -> Unit raise {
  boot(fake, config)
  match host_state.val {
    Some(state) => host_restore_sessions(state)
    None => ()
  }
}

///|
fn current() -> HostState raise {
  match host_state.val {
    Some(state) => state
    None => fail("test boot did not install a state")
  }
}

///|
fn config_with(plugins : Json, mcp : Json) -> String {
  Json::object({
    "provider": Json::string("test-provider"),
    "model": Json::string("test-model"),
    "plugins": plugins,
    "mcp": mcp,
  }).stringify()
}

///|
fn warning_texts(fake : FakeHost) -> Array[String] {
  let texts : Array[String] = []
  for raw in fake.emitted {
    match parse_json(raw) {
      Some(Object(fields)) =>
        if fields.get("type") is Some(String("warning")) {
          match fields.get("text") {
            Some(String(text)) => texts.push(text)
            _ => ()
          }
        }
      _ => ()
    }
  }
  texts
}

///|
fn definition_named(
  runtime : @tools.ToolRuntime[HostService],
  name : String,
) -> @tools.ToolDefinition? {
  for definition in runtime.definitions() {
    if definition.name == name {
      return Some(definition)
    }
  }
  None
}

///|
fn test_event(
  index : Int,
  data : @session.SessionEventData,
) -> @session.SessionEvent {
  {
    seq: @session.session_seq(index).unwrap(),
    time: index.to_int64(),
    data,
    ignorable: false,
    surface_op: None,
    source_event_seqs: None,
  }
}

///|
fn file_lines(content : String) -> Array[String] {
  let lines : Array[String] = []
  for line in content.split("\n").collect() {
    let trimmed = line.to_owned()
    if trimmed != "" {
      lines.push(trimmed)
    }
  }
  lines
}

///|
test "plugin manifests mount tools and prompt sections, warn on broken entries, and exempt read-only tools from approval" {
  let fake = FakeHost::new()
  let plugins : Json = @json.parse(
    "[{\"name\":\"alpha\",\"tools\":[{\"entryId\":\"read-tool\",\"name\":\"alpha_read\",\"description\":\"Reads.\",\"parameters\":{\"query\":{\"type\":\"string\"}},\"readOnly\":true},{\"entryId\":\"write-tool\",\"name\":\"alpha_write\"},{\"entryId\":\"broken\",\"name\":\"\"}],\"prompts\":[{\"entryId\":\"guide\",\"markdown\":\"# Guide\",\"order\":5},{\"entryId\":\"empty\",\"markdown\":\"\"}]},{\"name\":\"beta\",\"prompts\":[{\"markdown\":\"# Beta\"}]}]",
  )
  boot(fake, config_with(plugins, Json::array([])))
  let state = current()
  // Broken entries warn and are skipped; a markdown-less prompt is not an
  // entry at all, so it warns nothing.
  assert_eq(warning_texts(fake), [
    "plugin alpha tool entry missing entryId/name; skipped",
  ])
  assert_eq(state.plugin_tools, ["alpha_read", "alpha_write"])
  assert_eq(state.plugin_prompt_sections, ["guide", "beta"])
  // The readOnly flag is the only thing that joins the approval-exempt list.
  assert_eq(state.readonly_tools, ["read", "glob", "grep", "alpha_read"])
  assert_true(
    approval_gate_reason("alpha_read", "ask", state.readonly_tools) is None,
  )
  assert_eq(
    approval_gate_reason("alpha_write", "ask", state.readonly_tools),
    Some("user approval required for tool \"alpha_write\""),
  )
  assert_true(
    approval_gate_reason("alpha_write", "never", state.readonly_tools) is None,
  )
  // Both tools are on the runtime's visible surface with the manifest schema
  // and the default description when the manifest omits one.
  let read_tool = definition_named(state.tools, "alpha_read").unwrap()
  assert_eq(
    read_tool.parameters,
    Json::object({
      "type": Json::string("object"),
      "properties": Json::object({
        "query": Json::object({ "type": Json::string("string") }),
      }),
    }),
  )
  assert_eq(
    definition_named(state.tools, "alpha_write").unwrap().description,
    "Plugin-provided tool.",
  )
  // abi_status reports the same contributions.
  match @json.parse(abi_status("")) {
    Object(fields) =>
      match fields.get("data") {
        Some(Object(data)) => {
          assert_eq(
            data.get("pluginTools"),
            Some(
              Json::array(
                ["alpha_read", "alpha_write"].map(fn(name) {
                  Json::string(name)
                }),
              ),
            ),
          )
          assert_eq(
            data.get("pluginPromptSections"),
            Some(
              Json::array(["guide", "beta"].map(fn(id) { Json::string(id) })),
            ),
          )
          assert_eq(data.get("mcpTools"), Some(Json::array([])))
        }
        _ => fail("abi_status payload missing")
      }
    _ => fail("abi_status returned non-object")
  }
}

///|
test "mcp manifests mount qualified proxy tools, forward the proxy request, and report them" {
  let fake = FakeHost::new()
  let mcp : Json = @json.parse(
    "[{\"server\":\"files\",\"tools\":[{\"name\":\"read\",\"description\":\"Read a file\",\"parameters\":{\"path\":{\"type\":\"string\"}}},{\"name\":\"\"}]},{\"tools\":[]}]",
  )
  boot(fake, config_with(Json::array([]), mcp))
  let state = current()
  assert_eq(warning_texts(fake), [
    "mcp server \"files\" tool entry missing name; skipped", "mcp manifest entry missing server name; skipped",
  ])
  assert_eq(state.mcp_tools, ["mcp__files__read"])
  // MCP tools are never read-only: the approval gate still applies.
  assert_eq(state.readonly_tools, ["read", "glob", "grep"])
  assert_eq(
    approval_gate_reason("mcp__files__read", "ask", state.readonly_tools),
    Some("user approval required for tool \"mcp__files__read\""),
  )
  let proxy = definition_named(state.tools, "mcp__files__read").unwrap()
  assert_eq(proxy.description, "Read a file")
  assert_eq(
    proxy.parameters,
    Json::object({
      "type": Json::string("object"),
      "properties": Json::object({
        "path": Json::object({ "type": Json::string("string") }),
      }),
    }),
  )
  // The proxy forwards server + raw tool + arguments under op "mcp_tool"
  // through the same exec seam, with the session cwd.
  let args : Json = @json.parse("{\"path\":\"a.txt\"}")
  fake.exec_answer.val = Some("{\"ok\":true,\"data\":{\"text\":\"hi\"}}")
  let data = local_exec(
    state.io,
    state.agents,
    None,
    "mcp_tool",
    mcp_exec_fields("files", "read", args),
  )
  assert_eq(data, Json::object({ "text": Json::string("hi") }))
  assert_eq(fake.execs.length(), 1)
  match @json.parse(fake.execs[0]) {
    Object(fields) => {
      assert_eq(fields.get("op"), Some(Json::string("mcp_tool")))
      assert_eq(fields.get("server"), Some(Json::string("files")))
      assert_eq(fields.get("tool"), Some(Json::string("read")))
      assert_eq(fields.get("args"), Some(args))
      assert_eq(fields.get("cwd"), Some(Json::string("")))
    }
    _ => fail("proxy request is not an object")
  }
  // A host error is re-raised with its text (the pipeline turns it into an
  // isError result).
  fake.exec_answer.val = Some("{\"ok\":false,\"error\":\"mcp exploded\"}")
  let caught = try {
    let _ = local_exec(
      state.io,
      state.agents,
      None,
      "mcp_tool",
      mcp_exec_fields("files", "read", args),
    )
    ""
  } catch {
    error => @llm.error_chain(error)
  }
  assert_eq(caught, "mcp exploded")
  // abi_status reports the qualified name.
  match @json.parse(abi_status("")) {
    Object(fields) =>
      match fields.get("data") {
        Some(Object(data)) =>
          assert_eq(
            data.get("mcpTools"),
            Some(Json::array([Json::string("mcp__files__read")])),
          )
        _ => fail("abi_status payload missing")
      }
    _ => fail("abi_status returned non-object")
  }
}

///|
test "fork plans copy the inclusive boundary and derive the child title" {
  let events : Array[@session.SessionEvent] = [
    test_event(0, @session.TurnStart({ turn: 1, })),
    test_event(1, @session.TurnEnd({ turn: 1, reason: @session.Completed, })),
    test_event(2, @session.TurnStart({ turn: 2, })),
    test_event(
      3,
      @session.Extension(
        "session/title",
        Json::object({ "title": Json::string("note") }),
      ),
    ),
  ]
  // Default boundary: through the latest completed turn (inclusive).
  let plan = fork_plan(events, "")
  assert_eq(plan.cut, 2)
  assert_eq(plan.offset.value, 2)
  assert_eq(plan.seed.length(), 2)
  assert_eq(plan.seed[1].seq.value, 1)
  // An explicit boundary is the inclusive seq, so the child inherits one more
  // event than the number names.
  let whole = fork_plan(events, "3")
  assert_eq(whole.cut, 4)
  assert_eq(whole.offset.value, 4)
  // Out-of-range and non-numeric boundaries are rejected.
  let out_of_range = try {
    let _ = fork_plan(events, "4")
    ""
  } catch {
    error => @llm.error_chain(error)
  }
  assert_eq(out_of_range, "fork boundary out of range: 4 of 4")
  let wrong_type = try {
    let _ = fork_plan(events, "\"x\"")
    ""
  } catch {
    error => @llm.error_chain(error)
  }
  assert_eq(wrong_type, "fork boundary must be a number or null")
  // A session with no completed turn cannot fork.
  let unfinished = try {
    let _ = fork_plan([test_event(0, @session.TurnStart({ turn: 1, }))], "")
    ""
  } catch {
    error => @llm.error_chain(error)
  }
  assert_eq(
    unfinished, "session/fork-unavailable: the session has no completed turn",
  )
  // Rows are the events above the tap cursor, once each, in seq order.
  let (all_rows, all_cursor) = fork_rows(events, -1)
  assert_eq(all_cursor, 3)
  assert_eq(all_rows.length(), 4)
  let mut expected = 0
  for row in all_rows {
    match @session.event_from_json(@json.parse(row)) {
      Ok(event) => assert_eq(event.seq.value, expected)
      Err(message) => fail(message)
    }
    expected = expected + 1
  }
  let (tail_rows, tail_cursor) = fork_rows(events, 1)
  assert_eq(tail_cursor, 3)
  assert_eq(tail_rows.length(), 2)
  match @session.event_from_json(@json.parse(tail_rows[0])) {
    Ok(event) => assert_eq(event.seq.value, 2)
    Err(message) => fail(message)
  }
  // Title increments: ASCII and full-width counters bump, a bare title gets
  // " (1)", and a blank title stays blank.
  assert_eq(increase_fork_title("Alpha"), "Alpha (1)")
  assert_eq(increase_fork_title("Alpha (1)"), "Alpha (2)")
  assert_eq(increase_fork_title("Alpha (9)"), "Alpha (10)")
  assert_eq(increase_fork_title("Alpha（2）"), "Alpha (3)")
  assert_eq(increase_fork_title("  Alpha (3)  "), "Alpha (4)")
  assert_eq(increase_fork_title(""), "")
  assert_eq(increase_fork_title("Alpha (x)"), "Alpha (x) (1)")
  // fork_title prefers the meta title and falls back to the log's title event.
  assert_eq(fork_title("Renamed", events), "Renamed (1)")
  let titled : Array[@session.SessionEvent] = [
    test_event(
      0,
      @session.Extension(
        "session/title",
        Json::object({ "title": Json::string("Logged") }),
      ),
    ),
  ]
  assert_eq(fork_title("", titled), "Logged (1)")
}

///|
test "forks of a live session persist one contiguous child log that restores" {
  let fake = FakeHost::new()
  let config = config_with(Json::array([]), Json::array([]))
  boot(fake, config)
  let state = current()
  let created = abi_create_session("/work")
  assert_true(@json.parse(created).stringify().contains("\"ok\":true"))
  let agent = state.agents.get(@session.session_id("s1")).unwrap()
  let session = agent.session()
  let _ = session.append(
    @session.UserMessage(
      @llm.create_user_message(
        id=@llm.message_id("u1"),
        content=[@llm.Text({ text: "hello", })],
        source=@llm.User,
      ),
    ),
    surface_op=@session.Append,
  )
  let _ = session.append(
    @session.TurnEnd({ turn: 1, reason: @session.Completed, }),
  )
  let _ = abi_rename_session("s1", "Alpha")
  // The source now holds user/message, turn/end, session/title (plus the
  // header line and the trailing empty segment the split keeps).
  assert_eq(fake.files.get("s1").unwrap().split("\n").collect().length(), 5)
  let forked = abi_fork_session("s1", "")
  match @json.parse(forked) {
    Object(fields) => {
      assert_eq(fields.get("ok"), Some(Json::boolean(true)))
      match fields.get("data") {
        Some(Object(data)) => {
          assert_eq(data.get("sessionId"), Some(Json::string("s2")))
          assert_eq(data.get("title"), Some(Json::string("Alpha (1)")))
          assert_eq(data.get("forkedFrom"), Some(Json::string("s1")))
          assert_eq(data.get("inheritedEvents"), Some(Json::number(2.0)))
        }
        _ => fail("fork payload missing")
      }
    }
    _ => fail("fork returned non-object")
  }
  // The child file is one contiguous log: header, the two seed rows, then the
  // title row the store tap appended.
  let lines = file_lines(fake.files.get("s2").unwrap())
  assert_eq(lines.length(), 5)
  match @json.parse(lines[0]) {
    Object(header) => {
      assert_eq(header.get("inheritedEventCount"), Some(Json::number(2.0)))
      assert_eq(header.get("isSeeded"), Some(Json::boolean(true)))
      // An ordinary fork is not a subagent child: no creator, no origin.
      assert_eq(header.get("parentSession"), None)
      assert_eq(header.get("origin"), None)
    }
    _ => fail("child header is not an object")
  }
  let mut expected = 0
  for index in 1..<lines.length() {
    match @session.event_from_json(@json.parse(lines[index])) {
      Ok(event) => assert_eq(event.seq.value, expected)
      Err(message) => fail(message)
    }
    expected = expected + 1
  }
  assert_eq(expected, 4)
  // Row 2 is the construction-log end-seed marker: the store tap cannot see
  // construction-time events, so the fork's own writer stored it exactly once,
  // and the tap appended the later title row after it.
  match @session.event_from_json(@json.parse(lines[3])) {
    Ok(event) => assert_eq(event.event_type(), "session/end-seed")
    Err(message) => fail(message)
  }
  match @session.event_from_json(@json.parse(lines[4])) {
    Ok(event) => assert_eq(event.event_type(), "session/title")
    Err(message) => fail(message)
  }
  // Forking the child again bumps the counter: the seed title is the child's
  // own display title.
  match @json.parse(abi_fork_session("s2", "")) {
    Object(fields) =>
      match fields.get("data") {
        Some(Object(data)) =>
          assert_eq(data.get("title"), Some(Json::string("Alpha (2)")))
        _ => fail("second fork payload missing")
      }
    _ => fail("second fork returned non-object")
  }
  // Boundary and no-completed-turn refusals stay on the error branch.
  let bad_boundary = abi_fork_session("s1", "99")
  assert_true(bad_boundary.contains("fork boundary out of range"))
  let _ = abi_create_session("")
  let no_turn = abi_fork_session("s4", "")
  assert_true(no_turn.contains("fork-unavailable"))
  // Restart: the restored child replays its copied prefix with contiguous
  // seqs, and its title comes back from the persisted title row.
  boot_restored(fake, config)
  let restored = current()
  assert_eq(restored.order, ["s1", "s2", "s3", "s4"])
  assert_eq(
    field_string(restored.metas.get("s2").unwrap(), "title"),
    Some("Alpha (1)"),
  )
  let child = restored.agents.get(@session.session_id("s2")).unwrap()
  let events = child.session().snapshot_events()
  // The restore keeps the durable inherited marker and appends the ordinary
  // resume marker exactly once, because the seeded log no longer ends in one.
  assert_eq(events.length(), 5)
  let mut index = 0
  for event in events {
    assert_eq(event.seq.value, index)
    index = index + 1
  }
  assert_eq(events[2].event_type(), "session/end-seed")
  assert_eq(events[3].event_type(), "session/title")
  assert_eq(events[4].event_type(), "session/end-seed")
  match events[4].data {
    @session.SessionEndSeed(data) => assert_false(data.inherited)
    _ => fail("resume marker is not an end-seed")
  }
  // A second restart is stable: the log already ends in a marker, so no third
  // one is appended and the seqs stay contiguous.
  boot_restored(fake, config)
  let again = current()
  let replay = again.agents
    .get(@session.session_id("s2"))
    .unwrap()
    .session()
    .snapshot_events()
  assert_eq(replay.length(), 5)
}

///|
test "stored headers keep the subagent origin across restore" {
  let header : @session.SessionHeader = {
    version: @session.SESSION_FORMAT_VERSION,
    id: @session.session_id("s9"),
    created_at: 42L,
    cwd: Some("/work"),
    parent_session: Some(@session.session_id("s1")),
    is_seeded: false,
    origin: Some(@session.Subagent),
    delegation_depth: Some(1),
    agent_preset: None,
  }
  let line = header_line_to_json(header, 0).stringify()
  let decoded = stored_header_from_line(line)
  assert_eq(decoded.header.origin, Some(@session.Subagent))
  assert_eq(decoded.header.parent_session, Some(@session.session_id("s1")))
  assert_eq(decoded.header.delegation_depth, Some(1))
  // End to end through the JSONL backend: a restored subagent keeps the origin
  // the interaction services gate on, so a restart cannot promote it to a root
  // caller.
  let fake = FakeHost::new()
  let event = test_event(
    0,
    @session.Extension(
      "session/title",
      Json::object({ "title": Json::string("Kid") }),
    ),
  )
  fake.files["s9"] = line +
    "\n" +
    @session.event_to_json(event).stringify() +
    "\n"
  let config = config_with(Json::array([]), Json::array([]))
  boot_restored(fake, config)
  let restored = current()
  let child = restored.agents.get(@session.session_id("s9")).unwrap()
  assert_eq(child.session().header.origin, Some(@session.Subagent))
  assert_eq(child.session().header.delegation_depth, Some(1))
}
