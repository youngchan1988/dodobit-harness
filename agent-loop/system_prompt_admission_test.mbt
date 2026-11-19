// Prepared-route prompt admission.
//
// Ported from deepseek-harness
// `packages/core/agent-loop/tests/system-prompt-admission.spec.ts` (416 lines):
// 13 templates, 27 instances, each named below with the line it comes from.
//
// The tail of the file adds the two empty-assembly prompt-order cases from
// `loop.spec.ts` (`:632`, `:652`), which sit outside that spec's 27 instances
// but exercise the same projection: no prompt at all, then a prompt arriving
// after an initially empty head.
//
// # The harness
//
// Upstream `harness()` (`spec.ts:24-54`) mounts the full plugin graph and
// registers two `MockAdapter`s — `capable` (which declares
// `systemPromptUpdate: 'in-history'`) and `plain` (which declares nothing) —
// then reads what each adapter received. The port's `LlmSeam`
// (`agent.mbt:LlmSeam`) *is* the adapter resolution boundary, so
// `AdmissionController::seam` stands in for both registrations: it answers
// `prepare_call` from the proposed config's `provider`, giving `capable`
// `@llm.InHistory` prompt updates and the test-settable tool-update mode
// (`capable.toolUpdate` upstream), and `plain` neither.
//
// The requests the seam sees are pre-projection (`LoopRequest` carries the live
// declarations and the recorded tool history); upstream asserted on
// `GenerateOptions`, which the LLM runtime has already passed through
// `projectToolUpdates` (`llm/index.ts:1107`). Every recorded request therefore
// applies `@llm.project_tool_updates` with the route's own mode before it is
// read, so `deferLoading`, stripped developer messages, and the declaration
// list are the adapter's view — the same facts `MockAdapter.requests` carried.
//
// `toPiContext` has no port: `expectPlain` here asserts the two facts it
// established (exactly one system message carrying the prompt, and no prompt
// text leaking into user messages) against the projected request.
//
// The replay invariant upstream pins inside its `llm/stream` hook
// (`spec.ts:41-49`) is asserted once per dispatched request, in the seam, over
// a detached `Session` rebuilt from the live session's snapshot events. TS also
// asserts `request.system` is undefined; the port's `LoopRequest` has no such
// field — the prompt always rides as a system-role message — so there is
// nothing to assert for that half.
//
// The assembling prompt is a mutable `PromptText::Dynamic` section, upstream's
// closure-assigned `prompt` (`spec.ts:35-38`), so every case changes the prompt
// without rebuilding the harness.

///|
/// One adapter-visible request: the loop's `LoopRequest` after its route's own
/// tool-update projection. Source: the `GenerateOptions` `MockAdapter` recorded.
struct AdmissionRequest {
  provider : String
  model : String
  temperature : Double?
  max_tokens : Int?
  /// The request's messages after projection, in wire order.
  messages : Array[@llm.RequestMessage]
  /// The declarations this route receives, after projection.
  tools : Array[@llm.ToolSchema]
  tool_history_updates : Int
}

///|
/// Build the adapter-visible view of one request.
fn admit_request(
  request : @agent_loop.LoopRequest,
  mode : @llm.ToolUpdate?,
) -> AdmissionRequest {
  let messages : Array[@llm.RequestMessage] = []
  for message in request.messages {
    messages.push(@llm.Durable(message))
  }
  let tools = match request.tools {
    Some(tools) => tools
    None => []
  }
  let projected = @llm.project_tool_updates(
    messages,
    tools,
    mode,
    history=Some(request.tool_history),
  )
  {
    provider: request.provider,
    model: request.model,
    temperature: request.temperature,
    max_tokens: request.max_tokens,
    messages: projected.messages,
    tools: projected.tools,
    tool_history_updates: request.tool_history.updates.length(),
  }
}

///|
/// The durable messages of one projected request, in order.
fn AdmissionRequest::durable(self : AdmissionRequest) -> Array[@llm.Message] {
  let messages : Array[@llm.Message] = []
  for message in self.messages {
    match message {
      @llm.Durable(message) => messages.push(message)
      @llm.RequestOnlyUser(_) => ()
    }
  }
  messages
}

///|
/// The text of every system message, upstream's `systemTexts()`
/// (`spec.ts:67-69`).
fn AdmissionRequest::system_texts(self : AdmissionRequest) -> Array[String] {
  let texts : Array[String] = []
  for message in self.durable() {
    if message.role is System {
      texts.push(message_text(message))
    }
  }
  texts
}

///|
/// The content of every developer message.
fn AdmissionRequest::developer_blocks(
  self : AdmissionRequest,
) -> Array[Array[@llm.ContentBlock]] {
  let blocks : Array[Array[@llm.ContentBlock]] = []
  for message in self.durable() {
    if message.role is Developer {
      blocks.push(message.content.copy())
    }
  }
  blocks
}

///|
/// The text of every user message.
fn AdmissionRequest::user_texts(self : AdmissionRequest) -> Array[String] {
  let texts : Array[String] = []
  for message in self.durable() {
    if message.role is User {
      texts.push(message_text(message))
    }
  }
  texts
}

///|
/// One declaration by name, as the route receives it.
fn AdmissionRequest::tool(
  self : AdmissionRequest,
  name : String,
) -> @llm.ToolSchema? {
  for tool in self.tools {
    if tool.name == name {
      return Some(tool)
    }
  }
  None
}

///|
/// The single system prompt a consolidated route carries: exactly one system
/// message, and no prompt text leaked into user turns. Upstream's
/// `expectPlain` (`spec.ts:71-79`) minus the `toPiContext` hoisting the port
/// has no equivalent for.
fn AdmissionRequest::expect_plain(
  self : AdmissionRequest,
  prompt : String,
) -> Unit raise {
  assert_eq(self.system_texts(), [prompt])
  for text in self.user_texts() {
    assert_false(text.contains("prompt one"))
    assert_false(text.contains("prompt two"))
  }
}

///|
/// What the seam observes and controls for one harness: the assembling prompt,
/// each route's declared capabilities, and every request either route received.
struct AdmissionController {
  /// The prompt body the assembling section renders, upstream's `setPrompt`.
  prompt : Ref[String]
  /// `capable`'s declared prompt-update mode. Upstream deletes the field in one
  /// case (`spec.ts:113`); `None` is that deletion.
  capable_prompt_update : Ref[@llm.SystemPromptUpdate?]
  /// `capable`'s declared tool-update mode, upstream's `capable.toolUpdate`.
  capable_tool_update : Ref[@llm.ToolUpdate?]
  /// Requests in dispatch order, both routes together.
  requests : Array[AdmissionRequest]
  /// How many times the route was resolved — upstream's `resolveModel` spy
  /// count (`spec.ts:244`, `:273`).
  prepare_calls : Ref[Int]
  /// Scripted responses consumed in dispatch order; past the end the route
  /// answers `ok`, which is the 8-response script upstream built.
  script : Ref[Array[Array[@llm.StreamChunk]]]
  cursor : Ref[Int]
  /// The agent a send is currently driving, so the replay invariant can name
  /// the session under it (the port's `LoopRequest` carries no session id).
  active : Ref[@agent.Agent[AgentLoopHost]?]
  /// Runs inside `prepare_call`, before the route resolves — the observation
  /// point upstream reaches by spying on `resolveModel` (`spec.ts:387-388`).
  prepare_hook : Ref[(() -> Unit)?]
}

///|
/// An empty controller with the prompt at upstream's opening value.
fn AdmissionController::new() -> AdmissionController {
  {
    prompt: { val: "prompt one", },
    capable_prompt_update: { val: Some(@llm.InHistory), },
    capable_tool_update: { val: None, },
    requests: [],
    prepare_calls: { val: 0, },
    script: { val: [], },
    cursor: { val: 0, },
    active: { val: None, },
    prepare_hook: { val: None, },
  }
}

///|
/// One dispatch closure for a route with the given tool-update mode: record the
/// adapter-visible request, check the replay invariant, then answer from the
/// script.
fn AdmissionController::stream_for(
  self : AdmissionController,
  mode : @llm.ToolUpdate?,
) -> (@agent_loop.LoopRequest) -> Array[@llm.StreamChunk] raise {
  fn(request) raise {
    // The request must be exactly the replay of the session's committed
    // events — not the live projection's cached state. Source: `spec.ts:41-49`.
    match self.active.val {
      Some(agent) => {
        let replay = @session.Session::create(
          agent.session().id(),
          seed=agent.session().snapshot_events(),
        ) catch {
          _ => abort("a committed session must replay")
        }
        assert_eq(request.messages, replay.derive_messages())
      }
      None => ()
    }
    self.requests.push(admit_request(request, mode))
    let index = self.cursor.val
    self.cursor.val = index + 1
    let script = self.script.val
    if index < script.length() {
      script[index]
    } else {
      text_response("ok")
    }
  }
}

///|
/// The seam both registered routes dispatch through.
fn AdmissionController::seam(self : AdmissionController) -> @agent_loop.LlmSeam {
  let default_stream = self.stream_for(None)
  {
    prepare_call: fn(config, _signal, _configure) {
      match self.prepare_hook.val {
        Some(hook) => hook()
        None => ()
      }
      self.prepare_calls.val = self.prepare_calls.val + 1
      let capable = config.provider == "capable"
      let system_prompt_update = if capable {
        self.capable_prompt_update.val
      } else {
        None
      }
      let tool_update = if capable {
        self.capable_tool_update.val
      } else {
        None
      }
      Ok(
        Some({
          config,
          adapter_defaults: { reasoning_effort: false, max_tokens: false, },
          system_prompt_update,
          context_window: None,
          tool_update,
          stream: self.stream_for(tool_update),
        }),
      )
    },
    stream: default_stream,
  }
}

///|
/// Everything one admission case drives.
struct AdmissionHarness {
  host : LoopHarness
  prompt : @system_prompt.SystemPrompt[AgentLoopHost]
  agent : @agent.Agent[AgentLoopHost]
  controller : AdmissionController
}

///|
/// Mount one admission harness: the loop, one `test` prompt section reading the
/// controller's mutable body, both routes on the seam, and one agent whose
/// selection starts on `capable` — upstream `harness()` (`spec.ts:24-54`), whose
/// `capable` registration is the one that declares in-history prompt updates.
fn admission_harness() -> AdmissionHarness raise {
  let controller = AdmissionController::new()
  let prompt_config : @system_prompt.PromptConfig = {
    include_harness_identity: false,
    include_runtime_context: true,
    persona_prefix: "",
    persona_suffix: "",
    tool_order: None,
  }
  let host = loop_harness(prompt_config~, llm_seam=controller.seam())
  let prompt = loop_prompt(host)
  let _ = loop_ok(
    prompt.section(
      @system_prompt.PromptSection::new(
        "test",
        0.0,
        @system_prompt.PromptText::Dynamic(fn(_context) {
          controller.prompt.val
        }),
      ),
    ),
  )
  let agent = loop_create(
    host,
    "admission",
    options=admission_options("capable"),
  )
  let _ = @agent.install_model_selection(host.agents, agent.ctx())
  controller.active.val = Some(agent)
  { host, prompt, agent, controller, }
}

///|
/// One route selection.
fn admission_selection(provider : String) -> @agent.ModelSelection {
  { provider, model: "model", reasoning_effort: None, }
}

///|
/// The route options an admission agent carries.
fn admission_options(provider : String) -> @agent.AgentOptions {
  {
    ..@agent.AgentOptions::none(),
    provider: Some(provider),
    model: Some("model"),
  }
}

///|
/// Queue one prompt and drain the driver, attributing any request it dispatches
/// to `agent` for the replay invariant.
fn AdmissionHarness::send_on(
  self : AdmissionHarness,
  agent : @agent.Agent[AgentLoopHost],
  text : String,
) -> Unit raise {
  self.controller.active.val = Some(agent)
  loop_followup(self.host, agent, text)
}

///|
/// Queue one prompt on this harness's own agent.
fn AdmissionHarness::send(self : AdmissionHarness, text : String) -> Unit raise {
  self.send_on(self.agent, text)
}

///|
/// Switch the provider the next step's assembly captures.
fn AdmissionHarness::select(
  self : AdmissionHarness,
  provider : String,
) -> Unit raise {
  self.agent.model().select(admission_selection(provider))
}

///|
/// Replace the assembling prompt body.
fn AdmissionHarness::set_prompt(self : AdmissionHarness, text : String) -> Unit {
  self.controller.prompt.val = text
}

///|
/// Declare `capable`'s tool-update mode.
fn AdmissionHarness::set_tool_update(
  self : AdmissionHarness,
  mode : @llm.ToolUpdate?,
) -> Unit {
  self.controller.capable_tool_update.val = mode
}

///|
/// Drop `capable`'s prompt-update declaration — upstream's
/// `delete capable.systemPromptUpdate` (`spec.ts:113`).
fn AdmissionHarness::drop_prompt_update(self : AdmissionHarness) -> Unit {
  self.controller.capable_prompt_update.val = None
}

///|
/// Script the responses the seam hands out, in dispatch order.
fn AdmissionHarness::set_script(
  self : AdmissionHarness,
  chunks : Array[Array[@llm.StreamChunk]],
) -> Unit {
  self.controller.script.val = chunks
}

///|
/// Every request a route received, in dispatch order.
fn AdmissionHarness::requests_on(
  self : AdmissionHarness,
  provider : String,
) -> Array[AdmissionRequest] {
  self.controller.requests.filter(fn(request) { request.provider == provider })
}

///|
/// Every request `capable` received.
fn AdmissionHarness::capable_requests(
  self : AdmissionHarness,
) -> Array[AdmissionRequest] {
  self.requests_on("capable")
}

///|
/// Every request `plain` received.
fn AdmissionHarness::plain_requests(
  self : AdmissionHarness,
) -> Array[AdmissionRequest] {
  self.requests_on("plain")
}

///|
/// The newest request a route received.
fn AdmissionHarness::last_on(
  self : AdmissionHarness,
  provider : String,
) -> AdmissionRequest {
  let requests = self.requests_on(provider)
  let length = requests.length()
  if length == 0 {
    abort("no request reached the " + provider + " route")
  }
  requests[length - 1]
}

///|
/// Register one content tool on the harness's registry and return its disposal
/// handle.
fn admission_register_tool(
  harness : AdmissionHarness,
  name : String,
  description? : String,
) -> @cordis.Disposable raise {
  let definition = admission_tool(name, description.unwrap_or(name + " tool"))
  loop_ok(harness.host.tools.register(definition))
}

///|
/// One content tool with a caller-chosen description; upstream's
/// `registerTool(ctx, name, description = name + ' tool')` typography is
/// collapsed to the name because the description only matters where a case
/// redefines a retained tool (`spec.ts:162`).
fn admission_tool(
  name : String,
  description : String,
) -> @tools.ToolDefinition raise Error {
  @tools.define_content_tool_fixture({
    name,
    description,
    parameters: Json::object({}),
    timeout_ms: None,
    is_concurrency_safe: Some(fn(_arguments) { true }),
    present_call: None,
    present_result: None,
    finalize_content: None,
    execute: fn(_arguments, _exec) { [@llm.Text({ text: "done", })] },
  })
}

///|
/// Every committed event of one kind, in log order.
fn admission_events(
  session : @session.Session,
  predicate : (@session.SessionEventData) -> Bool,
) -> Array[@session.SessionEvent] {
  let events : Array[@session.SessionEvent] = []
  for event in session.snapshot_events() {
    if predicate(event.data) {
      events.push(event)
    }
  }
  events
}

///|
/// The newest logged request header, or `None` before the first request.
fn admission_last_header(
  session : @session.Session,
) -> @session.RequestHeaderData? {
  let mut found : @session.RequestHeaderData? = None
  for event in session.snapshot_events() {
    match event.data {
      @session.RequestHeader(data) => found = Some(data)
      _ => ()
    }
  }
  found
}

///|
/// The reasons of every logged request header, in order.
fn admission_header_reasons(
  session : @session.Session,
) -> Array[@session.RequestHeaderReason] {
  let reasons : Array[@session.RequestHeaderReason] = []
  for event in session.snapshot_events() {
    match event.data {
      @session.RequestHeader(data) => reasons.push(data.reason)
      _ => ()
    }
  }
  reasons
}

///|
/// The durable event type names of one session, in order.
fn admission_event_types(session : @session.Session) -> Array[String] {
  session.snapshot_events().map(fn(event) { event.event_type() })
}

///|
/// The tool-change names of one block list, as `+name` / `-name`.
fn admission_change_names(blocks : Array[@llm.ContentBlock]) -> Array[String] {
  let names : Array[String] = []
  for block in blocks {
    match block {
      @llm.ToolAddition(name) => names.push("+" + name)
      @llm.ToolRemoval(name) => names.push("-" + name)
      _ => ()
    }
  }
  names
}

///|
/// The first `count` messages of a list.
fn admission_prefix(
  messages : Array[@llm.Message],
  count : Int,
) -> Array[@llm.Message] {
  let prefix : Array[@llm.Message] = []
  let mut index = 0
  while index < count && index < messages.length() {
    prefix.push(messages[index])
    index = index + 1
  }
  prefix
}

///|
/// Rebuild one session from another's committed events — the seed upstream's
/// resume cases hand `ctx.agents.create` (`spec.ts:204-207`).
fn admission_seed_of(
  session : @session.Session,
) -> Array[@session.SessionEvent] {
  session.snapshot_events()
}

///|
/// Create one agent seeded with `seed`, the way upstream resumes:
/// `ctx.agents.create({ sessionId, agentOptions, seed })` (`spec.ts:339-342`).
fn AdmissionHarness::create_seeded(
  self : AdmissionHarness,
  id : String,
  provider : String,
  seed : Array[@session.SessionEvent],
) -> @agent.Agent[AgentLoopHost] raise {
  let options : @agent.CreateAgentOptions[AgentLoopHost] = {
    ..@agent.CreateAgentOptions::of(@session.session_id(id)),
    seed: Some(seed),
    agent_options: Some(admission_options(provider)),
  }
  let handle = self.host.agents.create(options)
  handle.agent()
}

// --- Group 1: preserves earlier input and defers additions (spec.ts:83) ---

///|
/// `spec.ts:83` one instance: register a tool, send, change the prompt (and
/// optionally send again), then add a second tool. The new request must keep the
/// earlier messages as a prefix, carry both prompt versions, defer the newly
/// added declaration, and record its addition as an in-history developer block.
fn admission_case_preserves_earlier_input(
  tool_update : @llm.ToolUpdate,
  timing : String,
) -> Unit raise {
  let h = admission_harness()
  h.set_tool_update(Some(tool_update))
  let _ = admission_register_tool(h, "search")
  h.send("first")
  h.set_prompt("prompt two")
  if timing == "after-prompt-update" {
    h.send("second")
  }
  let previous = h.last_on("capable")

  let _ = admission_register_tool(h, "fetch")
  h.send("add fetch")
  let request = h.last_on("capable")
  let messages = request.durable()
  let earlier = previous.durable()
  assert_eq(admission_prefix(messages, earlier.length()), earlier)
  assert_eq(request.system_texts(), ["prompt one", "prompt two"])
  match request.tool("fetch") {
    Some(tool) => assert_true(tool.defer_loading)
    None => abort("the new request must declare the added tool")
  }
  assert_eq(request.developer_blocks().map(admission_change_names), [["+fetch"]])
  match admission_last_header(h.agent.session()) {
    Some(header) => {
      assert_eq(header.reason, @session.Change)
      assert_false(header.starts_series)
    }
    None => abort("the added tool must log a header")
  }
}

///|
/// Source: `spec.ts:83` — "preserves earlier input and defers additions:
/// simultaneous", with addition-only tool updates.
test "preserves earlier input and defers additions: simultaneous, addition-only (system-prompt-admission.spec.ts:83)" {
  admission_case_preserves_earlier_input(@llm.AdditionOnly, "simultaneous")
}

///|
/// Source: `spec.ts:83` — "preserves earlier input and defers additions:
/// simultaneous", with in-history tool updates.
test "preserves earlier input and defers additions: simultaneous, in-history (system-prompt-admission.spec.ts:83)" {
  admission_case_preserves_earlier_input(@llm.InHistory, "simultaneous")
}

///|
/// Source: `spec.ts:83` — "preserves earlier input and defers additions:
/// after-prompt-update", with addition-only tool updates.
test "preserves earlier input and defers additions: after-prompt-update, addition-only (system-prompt-admission.spec.ts:83)" {
  admission_case_preserves_earlier_input(
    @llm.AdditionOnly,
    "after-prompt-update",
  )
}

///|
/// Source: `spec.ts:83` — "preserves earlier input and defers additions:
/// after-prompt-update", with in-history tool updates.
test "preserves earlier input and defers additions: after-prompt-update, in-history (system-prompt-admission.spec.ts:83)" {
  admission_case_preserves_earlier_input(@llm.InHistory, "after-prompt-update")
}

// --- Group 2: consolidates when the prepared route cannot append prompts (spec.ts:107) ---

///|
/// `spec.ts:107`: after the route loses its prompt-update declaration, the next
/// request rebuilds a single prompt and a fresh declaration list.
fn admission_case_consolidates(tool_update : @llm.ToolUpdate) -> Unit raise {
  let h = admission_harness()
  h.set_tool_update(Some(tool_update))
  h.send("first")
  h.set_prompt("prompt two")
  h.send("second")
  h.drop_prompt_update()
  let _ = admission_register_tool(h, "fetch")
  h.send("add fetch")

  let request = h.last_on("capable")
  request.expect_plain("prompt two")
  match request.tool("fetch") {
    Some(tool) => assert_false(tool.defer_loading)
    None => abort("the consolidated request must declare the tool")
  }
  assert_eq(request.developer_blocks(), [])
}

///|
/// Source: `spec.ts:107` — "consolidates when the prepared route cannot append
/// prompts", addition-only.
test "consolidates when the prepared route cannot append prompts, addition-only (system-prompt-admission.spec.ts:107)" {
  admission_case_consolidates(@llm.AdditionOnly)
}

///|
/// Source: `spec.ts:107` — "consolidates when the prepared route cannot append
/// prompts", in-history.
test "consolidates when the prepared route cannot append prompts, in-history (system-prompt-admission.spec.ts:107)" {
  admission_case_consolidates(@llm.InHistory)
}

// --- Group 3: rebuilds declarations at a series start (spec.ts:123) ---

///|
/// `spec.ts:123`: a series start — declared by a pre-step listener for
/// `explicit`, or produced by a surface replacement for `replacement` —
/// rebuilds the declarations. An unchanged rendering keeps the surviving
/// prompt node in place instead of re-baselining node 0, so the previous
/// request stays a wire prefix (`2676c67f32`).
fn admission_case_rebuilds_at_series_start(
  tool_update : @llm.ToolUpdate,
  reason : String,
) -> Unit raise {
  let h = admission_harness()
  h.set_tool_update(Some(tool_update))
  h.send("first")
  h.set_prompt("prompt two")
  h.send("second")
  if reason == "explicit" {
    let _ = h.host.agents.on_pre_step(
      fn(_agent, _payload, next) {
        match next() {
          @agent.Reject => @agent.Reject
          @agent.Enter(enter) =>
            @agent.Enter({ ..enter, starts_request_series: true, })
        }
      },
      h.host.ctx,
    )
  } else {
    admission_replace_first_user(h.agent.session())
  }
  let _ = admission_register_tool(h, "fetch")
  h.send("add fetch")

  let request = h.last_on("capable")
  // The rendering is unchanged: the surviving node keeps its place and only
  // the declarations are rebuilt.
  assert_eq(request.system_texts(), ["prompt one", "prompt two"])
  match request.tool("fetch") {
    Some(tool) => assert_false(tool.defer_loading)
    None => abort("the rebuilt request must declare the tool")
  }
  assert_eq(request.developer_blocks(), [])
  match admission_last_header(h.agent.session()) {
    Some(header) => {
      assert_eq(header.reason, @session.Change)
      assert_true(header.starts_series)
    }
    None => abort("the series start must log a header")
  }
}

///|
/// Replace the first committed user message with a compaction checkpoint,
/// upstream's surface replacement at `spec.ts:135-138`.
fn admission_replace_first_user(session : @session.Session) -> Unit {
  let mut target : @session.SessionSeq? = None
  for event in session.snapshot_events() {
    match event.data {
      @session.UserMessage(_) => if target is None { target = Some(event.seq) }
      _ => ()
    }
  }
  match target {
    None => abort("the session has no user message to replace")
    Some(seq) =>
      try {
        let _ = session.append(
          @session.UserMessage(
            plugin_message("test-compaction", "compacted history"),
          ),
          surface_op=@session.Replace(seq, seq),
          source_event_seqs=[seq],
        )
      } catch {
        _ => abort("a same-node replacement must be accepted")
      }
  }
}

///|
/// Source: `spec.ts:123` — "rebuilds declarations without re-baselining an unchanged prompt at an
/// explicit series start", addition-only.
test "rebuilds declarations without re-baselining an unchanged prompt at an explicit series start, addition-only (system-prompt-admission.spec.ts:123)" {
  admission_case_rebuilds_at_series_start(@llm.AdditionOnly, "explicit")
}

///|
/// Source: `spec.ts:123` — "rebuilds declarations without re-baselining an unchanged prompt at an
/// explicit series start", in-history.
test "rebuilds declarations without re-baselining an unchanged prompt at an explicit series start, in-history (system-prompt-admission.spec.ts:123)" {
  admission_case_rebuilds_at_series_start(@llm.InHistory, "explicit")
}

///|
/// Source: `spec.ts:123` — "rebuilds declarations without re-baselining an unchanged prompt at a
/// replacement series start", addition-only.
test "rebuilds declarations without re-baselining an unchanged prompt at a replacement series start, addition-only (system-prompt-admission.spec.ts:123)" {
  admission_case_rebuilds_at_series_start(@llm.AdditionOnly, "replacement")
}

///|
/// Source: `spec.ts:123` — "rebuilds declarations without re-baselining an unchanged prompt at a
/// replacement series start", in-history.
test "rebuilds declarations without re-baselining an unchanged prompt at a replacement series start, in-history (system-prompt-admission.spec.ts:123)" {
  admission_case_rebuilds_at_series_start(@llm.InHistory, "replacement")
}

// --- Group 4: rebuilds retained declarations after a same-name change (spec.ts:151) ---

///|
/// `spec.ts:151`: redefining a retained tool forfeits prefix reuse, so the next
/// request rebuilds the declarations and drops the recorded updates.
fn admission_case_rebuilds_retained(
  tool_update : @llm.ToolUpdate,
) -> Unit raise {
  let h = admission_harness()
  h.set_tool_update(Some(tool_update))
  let dispose_search = admission_register_tool(h, "search")
  h.send("first")
  h.set_prompt("prompt two")
  let _ = admission_register_tool(h, "fetch")
  h.send("add fetch")
  match h.last_on("capable").tool("fetch") {
    Some(tool) => assert_true(tool.defer_loading)
    None => abort("the added tool must be declared")
  }

  dispose_search()
  let _ = admission_register_tool(
    h,
    "search",
    description="updated search tool",
  )
  h.send("use updated search")
  let request = h.last_on("capable")
  assert_eq(
    request.tools.map(fn(tool) {
      (tool.name, tool.description, tool.defer_loading)
    }),
    [("fetch", "fetch tool", false), ("search", "updated search tool", false)],
  )
  assert_eq(request.tool_history_updates, 0)
  assert_eq(request.developer_blocks(), [])
  assert_eq(request.system_texts(), ["prompt one", "prompt two"])
}

///|
/// Source: `spec.ts:151` — "rebuilds retained declarations after a same-name
/// definition changes", addition-only.
test "rebuilds retained declarations after a same-name definition changes, addition-only (system-prompt-admission.spec.ts:151)" {
  admission_case_rebuilds_retained(@llm.AdditionOnly)
}

///|
/// Source: `spec.ts:151` — "rebuilds retained declarations after a same-name
/// definition changes", in-history.
test "rebuilds retained declarations after a same-name definition changes, in-history (system-prompt-admission.spec.ts:151)" {
  admission_case_rebuilds_retained(@llm.InHistory)
}
// --- Group 5: clears every active prompt version (spec.ts:178) ---

///|
/// Whether any durable message of the request carries `needle`, upstream's
/// `JSON.stringify(toPiContext(request))` substring checks.
fn AdmissionRequest::mentions(self : AdmissionRequest, needle : String) -> Bool {
  let mut found = false
  for message in self.durable() {
    for block in message.content {
      match block {
        @llm.Text(text) => if text.text.contains(needle) { found = true }
        _ => ()
      }
    }
  }
  found
}

///|
/// Every committed `system/message` event, in log order.
fn admission_system_events(
  session : @session.Session,
) -> Array[@session.SessionEvent] {
  admission_events(session, fn(data) {
    match data {
      @session.SystemMessage(_) => true
      _ => false
    }
  })
}

///|
/// The turn of one `system/message` event.
fn admission_system_turn(event : @session.SessionEvent) -> Int {
  match event.data {
    @session.SystemMessage(data) => data.turn
    _ => abort("expected a system/message event")
  }
}

///|
/// The message one `system/message` event committed.
fn admission_system_message(event : @session.SessionEvent) -> @llm.Message {
  match event.data {
    @session.SystemMessage(data) => data.message
    _ => abort("expected a system/message event")
  }
}

///|
/// `spec.ts:178`: three prompt versions are active; switching route and
/// emptying the prompt normalizes every version to empty, and neither a repeat
/// send nor a resumed instance re-creates one until a prompt returns.
fn admission_case_clears_prompt_versions(provider : String) -> Unit raise {
  let h = admission_harness()
  h.send("first")
  h.set_prompt("prompt two")
  h.send("second")
  h.set_prompt("prompt three")
  h.send("third")
  assert_eq(h.capable_requests()[2].system_texts().length(), 3)
  h.select(provider)
  h.set_prompt("")
  h.send("clear")
  let cleared = h.last_on(provider)
  assert_eq(cleared.system_texts(), [])
  assert_false(cleared.mentions("prompt "))
  let clear_events = admission_system_events(h.agent.session()).filter(fn(
    event,
  ) {
    admission_system_turn(event) == 4
  })
  assert_eq(clear_events.length(), 3)
  for event in clear_events {
    assert_eq(admission_system_message(event).content, [])
    let source = event.source_event_seqs.unwrap_or([])
    assert_eq(source.length(), 1)
    assert_eq(event.surface_op, Some(@session.Replace(source[0], source[0])))
  }
  let count = admission_system_events(h.agent.session()).length()
  h.send("still clear")
  assert_eq(admission_system_events(h.agent.session()).length(), count)
  assert_eq(h.last_on(provider).system_texts(), [])
  let resumed = h.create_seeded(
    "cleared-resume",
    provider,
    admission_seed_of(h.agent.session()),
  )
  h.send_on(resumed, "resume clear")
  assert_eq(admission_system_events(resumed.session()).length(), count)
  assert_eq(h.last_on(provider).system_texts(), [])
  h.set_prompt("restored instruction")
  h.send_on(resumed, "restore")
  assert_eq(h.last_on(provider).system_texts(), ["restored instruction"])
  assert_false(h.last_on(provider).mentions("prompt "))
}

///|
/// Source: `spec.ts:178` — "clears every active prompt version on capable
/// routes across repeated requests and resume".
test "clears every active prompt version on capable routes across repeated requests and resume (system-prompt-admission.spec.ts:178)" {
  admission_case_clears_prompt_versions("capable")
}

///|
/// Source: `spec.ts:178` — "clears every active prompt version on plain routes
/// across repeated requests and resume".
test "clears every active prompt version on plain routes across repeated requests and resume (system-prompt-admission.spec.ts:178)" {
  admission_case_clears_prompt_versions("plain")
}

// --- Group 6: keeps surviving prompt versions at a series start (spec.ts:217) ---

///|
/// `spec.ts:217`: a series start — declared by a listener for `explicit`, or
/// produced by a tool-set change on a route that cannot carry in-history
/// updates for `tools` — whose rendering is unchanged emits NO system event:
/// the surviving node keeps its place, so the previous request stays a wire
/// prefix. Only the declarations are rebuilt.
fn admission_case_keeps_surviving(reason : String) -> Unit raise {
  let h = admission_harness()
  h.send("first")
  h.set_prompt("prompt two")
  h.send("second")
  let system_events = admission_system_events(h.agent.session()).length()
  if reason == "explicit" {
    let _ = h.host.agents.on_pre_step(
      fn(_agent, _payload, next) {
        match next() {
          @agent.Reject => @agent.Reject
          @agent.Enter(enter) =>
            @agent.Enter({ ..enter, starts_request_series: true, })
        }
      },
      h.host.ctx,
    )
  } else {
    let _ = admission_register_tool(h, "extra")
  }
  h.send("third")
  let request = h.capable_requests()[2]
  assert_eq(request.system_texts(), ["prompt one", "prompt two"])
  assert_eq(admission_system_events(h.agent.session()).length(), system_events)
  match admission_last_header(h.agent.session()) {
    Some(header) =>
      if reason == "explicit" {
        assert_eq(header.reason, @session.Series)
      } else {
        // A tool-schema change starts the prompt series without a system event;
        // the header records the declaration change, not a series flag.
        assert_eq(header.reason, @session.Change)
        assert_false(header.starts_series)
        assert_true(request.tool("extra") is Some(_))
      }
    None => abort("the series start must log a header")
  }
}

///|
/// Source: `spec.ts:217` — "keeps surviving prompt versions with unchanged text
/// at an explicit series start".
test "keeps surviving prompt versions with unchanged text at an explicit series start (system-prompt-admission.spec.ts:217)" {
  admission_case_keeps_surviving("explicit")
}

///|
/// Source: `spec.ts:217` — "keeps surviving prompt versions with unchanged text
/// at a tools series start".
test "keeps surviving prompt versions with unchanged text at a tools series start (system-prompt-admission.spec.ts:217)" {
  admission_case_keeps_surviving("tools")
}

// --- Group 8: normalizes capable history on a plain route (spec.ts:284) ---

///|
/// `spec.ts:284`: a route that cannot carry in-history prompts collapses the
/// two capable prompt nodes into one, replacing the surplus node with empty
/// content and the head with the effective prompt; the next request reuses it.
fn admission_case_normalizes_on_plain(changed : Bool) -> Unit raise {
  let h = admission_harness()
  h.send("first")
  h.set_prompt("prompt two")
  h.send("second")
  assert_eq(h.capable_requests()[1].system_texts().length(), 2)
  h.select("plain")
  if changed {
    h.set_prompt("prompt three")
  }
  h.send("third")
  let prompt = if changed { "prompt three" } else { "prompt two" }
  h.plain_requests()[0].expect_plain(prompt)
  let replacements = admission_system_events(h.agent.session()).filter(fn(
    event,
  ) {
    match event.surface_op {
      Some(@session.Replace(_, _)) => true
      _ => false
    }
  })
  assert_eq(replacements.length(), 2)
  assert_eq(admission_system_message(replacements[0]).content, [])
  for event in replacements {
    let source = event.source_event_seqs.unwrap_or([])
    assert_eq(source.length(), 1)
    assert_eq(event.surface_op, Some(@session.Replace(source[0], source[0])))
  }
  h.send("fourth")
  assert_eq(admission_system_events(h.agent.session()).length(), 4)
  h.plain_requests()[1].expect_plain(prompt)
}

///|
/// Source: `spec.ts:284` — "normalizes capable history on a plain route,
/// changed=false".
test "normalizes capable history on a plain route, changed=false (system-prompt-admission.spec.ts:284)" {
  admission_case_normalizes_on_plain(false)
}

///|
/// Source: `spec.ts:284` — "normalizes capable history on a plain route,
/// changed=true".
test "normalizes capable history on a plain route, changed=true (system-prompt-admission.spec.ts:284)" {
  admission_case_normalizes_on_plain(true)
}

// --- Group 9: appends on the first capable request after a plain route (spec.ts:306) ---

///|
/// Source: `spec.ts:306` — "appends on the first capable request after a plain
/// route". The first prompt opened a plain series; the capable request appends
/// the new version after it, and the route switch contributes the notice.
test "appends on the first capable request after a plain route (system-prompt-admission.spec.ts:306)" {
  let h = admission_harness()
  h.select("plain")
  h.send("first")
  h.select("capable")
  h.set_prompt("prompt two")
  h.send("second")
  let request = h.capable_requests()[0]
  assert_eq(request.system_texts(), ["prompt one", "prompt two"])
  let messages = request.durable()
  assert_eq(roles(messages), [
    "system", "user", "assistant", "system", "user", "user",
  ])
  let length = messages.length()
  assert_eq(message_text(messages[length - 2]), "second")
  let notice = "[model changed: assistant turns above this point were generated by plain/model; the session continues with capable/model]"
  assert_eq(message_text(messages[length - 1]), notice)
  let notices : Array[@llm.Message] = []
  for event in h.agent.session().snapshot_events() {
    match event.data {
      @session.UserMessage(message) =>
        match message.source {
          @llm.Named(kind, _) =>
            if kind == "model-selection" {
              notices.push(message)
            }
          _ => ()
        }
      _ => ()
    }
  }
  assert_eq(notices.length(), 1)
  assert_eq(
    notices[0].source,
    @llm.Named("model-selection", @llm.Notice("plain/model → capable/model")),
  )
}

// --- Group 13: keeps generic config changes and concurrent selection (spec.ts:401) ---

///|
/// Source: `spec.ts:401` — "keeps generic config changes and concurrent
/// selection on the same prepared route". A request listener that switches the
/// selection *after* the config resolved and adds generic controls must not
/// move this request to the new route.
test "keeps generic config changes and concurrent selection on the same prepared route (system-prompt-admission.spec.ts:401)" {
  let h = admission_harness()
  h.send("first")
  h.set_prompt("prompt two")
  let _ = h.host.agents.on_request(
    fn(agent, _payload, next) {
      let config = next()
      let _ = agent.model().select(admission_selection("plain")) catch {
          _ => ()
        }
      { ..config, temperature: Some(0.5), max_tokens: Some(100), }
    },
    h.host.ctx,
  )
  h.send("second")
  assert_eq(h.plain_requests().length(), 0)
  let request = h.capable_requests()[1]
  assert_eq(request.model, "model")
  assert_eq(request.temperature, Some(0.5))
  assert_eq(request.max_tokens, Some(100))
  assert_eq(request.system_texts().length(), 2)
  assert_eq(user_messages(h.agent.session()).length(), 2)
}

// --- Group 10: resumes capable history with first pre-step replacement (spec.ts:334) ---

///|
/// `spec.ts:334`: a capable instance resumed from the committed events keeps
/// both prompt versions. A first-pre-step surface replacement still starts a
/// series, but the rendering is unchanged, so the nodes stay in place.
fn admission_case_resumes_capable(replace : Bool) -> Unit raise {
  let h = admission_harness()
  h.send("first")
  h.set_prompt("prompt two")
  h.send("second")
  let resumed = h.create_seeded(
    "resumed-capable",
    "capable",
    admission_seed_of(h.agent.session()),
  )
  if replace {
    let target = resumed.id()
    let _ = h.host.agents.on_pre_step(
      fn(agent, _payload, next) {
        if agent.id() == target {
          admission_replace_first_user(agent.session())
        }
        next()
      },
      h.host.ctx,
    )
  }
  h.send_on(resumed, "resume")
  assert_eq(h.capable_requests()[2].system_texts(), ["prompt one", "prompt two"])
  assert_eq(admission_header_reasons(resumed.session()), [
    @session.Initial,
    @session.Resume,
  ])
}

///|
/// Source: `spec.ts:334` — "resumes capable history with first pre-step
/// replacement=false".
test "resumes capable history with first pre-step replacement=false (system-prompt-admission.spec.ts:334)" {
  admission_case_resumes_capable(false)
}

///|
/// Source: `spec.ts:334` — "resumes capable history with first pre-step
/// replacement=true".
test "resumes capable history with first pre-step replacement=true (system-prompt-admission.spec.ts:334)" {
  admission_case_resumes_capable(true)
}

// --- Group 11: normalizes restored history under the resumed instance route (spec.ts:360) ---

///|
/// Source: `spec.ts:360` — "normalizes restored history under the resumed
/// instance route". The resumed instance declares a plain route, so the two
/// restored prompt versions collapse on its first request, logged as a resume.
test "normalizes restored history under the resumed instance route (system-prompt-admission.spec.ts:360)" {
  let h = admission_harness()
  h.send("first")
  h.set_prompt("prompt two")
  h.send("second")
  let resumed = h.create_seeded(
    "resumed",
    "plain",
    admission_seed_of(h.agent.session()),
  )
  // The resumed instance declares its route durably, matching upstream
  // `spec.ts:421-425`'s setup. The port records it immediately after creation
  // because `create_seeded` exposes no setup hook; setup now runs after
  // `session/created`, so it could record the same selection.
  resumed.model().select(admission_selection("plain"))
  h.send_on(resumed, "resume")
  h.plain_requests()[0].expect_plain("prompt two")
  match admission_last_header(resumed.session()) {
    Some(header) => assert_eq(header.reason, @session.Resume)
    None => abort("the resumed request must log a header")
  }
}

// --- Group 12: cancels during request/prepare (spec.ts:372) ---

///|
/// The observation upstream's `observe()` makes before it cancels
/// (`spec.ts:376-384`): the step is open, and no prompt, input, or header has
/// been admitted yet. Non-raising so it can run inside a waterfall listener.
fn admission_observe_pre_admission(
  h : AdmissionHarness,
  stage : String,
) -> Unit {
  let types = admission_event_types(h.agent.session())
  if !types.contains("step/start") {
    abort("[" + stage + "] the step must be open before admission")
  }
  for forbidden in ["system/message", "user/message", "request/header"] {
    if types.contains(forbidden) {
      abort("[" + stage + "] " + forbidden + " must not be admitted yet")
    }
  }
}

///|
/// `spec.ts:372`: cancelling from the request waterfall (`request`) or from
/// route resolution (`prepare`) leaves a balanced empty step and commits no
/// prompt, input, or header. The synchronous driver has no suspension inside
/// the step, so the upstream shape — park on a resolver, cancel, release — is
/// reproduced by doing both from the observable hook itself; the snapshot the
/// hook reads is the same one upstream read before releasing.
fn admission_case_cancels(stage : String) -> Unit raise {
  let h = admission_harness()
  let cancel = fn() {
    admission_observe_pre_admission(h, stage)
    (h.agent.driver().cancel)(
      @session.User,
      @agent.CancelOptions::discard_inbox(),
    ) catch {
      _ => abort("[" + stage + "] cancelling a running step must be accepted")
    }
  }
  if stage == "request" {
    let _ = h.host.agents.on_request(
      fn(_agent, _payload, next) {
        cancel()
        next()
      },
      h.host.ctx,
    )
  } else {
    h.controller.prepare_hook.val = Some(cancel)
  }
  h.send("cancelled")
  assert_eq(h.controller.requests.length(), 0)
  let types = admission_event_types(h.agent.session())
  assert_eq(
    types.filter(fn(name) { name == "step/start" || name == "step/end" }),
    ["step/start", "step/end"],
  )
  assert_eq(
    types.filter(fn(name) {
      name == "system/message" ||
      name == "user/message" ||
      name == "request/header"
    }),
    [],
  )
}

///|
/// Source: `spec.ts:372` — "cancels during request with a balanced empty step
/// before input admission".
test "cancels during request with a balanced empty step before input admission (system-prompt-admission.spec.ts:372)" {
  admission_case_cancels("request")
}

///|
/// Source: `spec.ts:372` — "cancels during prepare with a balanced empty step
/// before input admission".
test "cancels during prepare with a balanced empty step before input admission (system-prompt-admission.spec.ts:372)" {
  admission_case_cancels("prepare")
}

// --- Group 7: reconciles compaction retries without replaying admission (spec.ts:240) ---

///|
/// One streamed context-window failure. Source: `spec.ts:241`.
fn admission_overflow() -> Array[@llm.StreamChunk] {
  [
    @llm.Finish(
      @llm.Error({
        message: "context window exceeded",
        code: "CONTEXT_LENGTH",
        status: None,
        provider_retry_after_ms: None,
        request_id: None,
        offload_images: None,
      }),
      None,
    ),
  ]
}

///|
/// Replace the span from the first user node (or only the newest prompt node,
/// when `retain_older`) through the newest prompt node with one compaction
/// checkpoint. Source: `spec.ts:257-263`.
fn admission_compact(session : @session.Session, retain_older : Bool) -> Unit {
  let nodes = match session.surface().nodes() {
    Ok(nodes) => nodes
    Err(_) => abort("the surface must fold")
  }
  let mut latest : Int = -1
  for index, seq in nodes {
    match session.event_at(seq) {
      Some(event) =>
        match event.data {
          @session.SystemMessage(_) => latest = index
          _ => ()
        }
      None => ()
    }
  }
  if latest < 0 {
    abort("the session has no prompt node to compact")
  }
  let start = if retain_older {
    latest
  } else if nodes.length() > 1 {
    1
  } else {
    abort("the session has no older tail to drop")
  }
  let replaced : Array[@session.SessionSeq] = []
  for index = start; index <= latest; index = index + 1 {
    replaced.push(nodes[index])
  }
  try {
    let _ = session.append(
      @session.UserMessage(
        plugin_message("test-compaction", "compacted history"),
      ),
      surface_op=@session.Replace(nodes[start], nodes[latest]),
      source_event_seqs=replaced,
    )
  } catch {
    _ => abort("the compaction replacement must be accepted")
  }
}

///|
/// `spec.ts:240`: two context-window failures are retried inside one step. The
/// assembly and the pre-step decision run once, the accepted assembly is
/// reused (a prompt change during the retry must not be admitted), and each
/// retry re-runs route resolution and the compaction-aware projection.
fn admission_case_compaction_retry(retain_older : Bool) -> Unit raise {
  let h = admission_harness()
  h.set_script([
    text_response("one"),
    text_response("two"),
    admission_overflow(),
    admission_overflow(),
    text_response("done"),
  ])
  h.send("first")
  h.set_prompt("prompt two")
  h.send("second")
  h.set_prompt("prompt three")
  let assemblies : Ref[Int] = { val: 0, }
  let pre_steps : Ref[Int] = { val: 0, }
  let attempts : Ref[Int] = { val: 0, }
  let _ = h.prompt.on_assemble(h.host.ctx, fn(_assembly, _context, next) {
    assemblies.val = assemblies.val + 1
    next()
  })
  let _ = h.host.agents.on_pre_step(
    fn(_agent, _payload, next) {
      pre_steps.val = pre_steps.val + 1
      next()
    },
    h.host.ctx,
  )
  let _ = h.host.agents.on_request_error(
    fn(agent, payload, _next) {
      if payload.failure.code != "CONTEXT_LENGTH" {
        abort("the retry hook saw an unexpected failure")
      }
      if attempts.val == 0 {
        attempts.val = attempts.val + 1
        admission_compact(agent.session(), retain_older)
        // A retry must retain the assembly accepted for this step, not pick up
        // new sections. Source: `spec.ts:264-265`.
        h.set_prompt("not admitted until next step")
      }
      Some(@agent.Retry)
    },
    h.host.ctx,
  )
  h.send("third")
  let requests = h.capable_requests()
  assert_eq(requests.length(), 5)
  assert_eq(h.controller.prepare_calls.val, 5)
  assert_eq(assemblies.val, 1)
  assert_eq(pre_steps.val, 1)
  requests[3].expect_plain("prompt three")
  assert_eq(requests[4].messages, requests[3].messages)
  let retried = requests[3].durable()
  assert_eq(retried[retried.length() - 1].content, [
    @llm.Text({ text: "third", }),
  ])
  let events = h.agent.session().snapshot_events()
  assert_eq(
    events.filter(fn(event) { event.data is @session.StepStart(_) }).length(),
    3,
  )
  assert_eq(
    events
    .filter(fn(event) {
      match event.data {
        @session.UserMessage(message) => message.source is @llm.User
        _ => false
      }
    })
    .length(),
    3,
  )
  assert_eq(admission_header_reasons(h.agent.session()), [
    @session.Initial,
    @session.Series,
  ])
  let turn_three = admission_system_events(h.agent.session()).filter(fn(event) {
    admission_system_turn(event) == 3
  })
  assert_true(turn_three.length() > 0)
  assert_false(
    turn_three[turn_three.length() - 1].surface_op == Some(@session.Append),
  )
}

///|
/// Source: `spec.ts:240` — "reconciles compaction retries without replaying
/// admission, older tail survives=false".
test "reconciles compaction retries without replaying admission, older tail survives=false (system-prompt-admission.spec.ts:240)" {
  admission_case_compaction_retry(false)
}

///|
/// Source: `spec.ts:240` — "reconciles compaction retries without replaying
/// admission, older tail survives=true".
test "reconciles compaction retries without replaying admission, older tail survives=true (system-prompt-admission.spec.ts:240)" {
  admission_case_compaction_retry(true)
}

// --- Empty-assembly prompt order (loop.spec.ts:632, :652) ---

///|
/// A harness for the two `loop.spec.ts` empty-assembly cases: the stock loop
/// prompt (harness identity, no persona — upstream `harness(adapter)`'s
/// default) and one agent on the `plain` route, which is the capability the
/// upstream `MockAdapter` in those cases declares.
///
/// No model selection is installed: upstream's `loop.spec.ts` harness passes
/// the route through `ctx.agentLoop.create(..., { provider, model })`, so the
/// agent's own options are the route.
fn admission_assembly_harness(id : String) -> AdmissionHarness raise {
  let controller = AdmissionController::new()
  let host = loop_harness(llm_seam=controller.seam())
  let prompt = loop_prompt(host)
  let agent = loop_create(host, id, options=admission_options("plain"))
  controller.active.val = Some(agent)
  { host, prompt, agent, controller, }
}

///|
/// Source: `loop.spec.ts:632` — "sends no system message when
/// system-prompt/assemble short-circuits with an empty assembly". A deployment
/// that drops the harness openers gets no system prompt: the surface keeps one
/// empty system node, and the request carries only its user turn.
///
/// Upstream asserts `'system' in request === false`; the port's `LoopRequest`
/// has no `system` field at all, so the same fact is that the request carries
/// no system-role message.
test "sends no system message when system-prompt/assemble short-circuits with an empty assembly (loop.spec.ts:632)" {
  let h = admission_assembly_harness("a-no-system")
  let _ = h.prompt.on_assemble(h.host.ctx, fn(_assembly, _context, _next) {
    @system_prompt.PromptPresentation::empty()
  })
  h.send("hi")
  let requests = h.plain_requests()
  assert_eq(requests.length(), 1)
  assert_eq(requests[0].system_texts(), [])
  assert_eq(roles(requests[0].durable()), ["user"])
  let systems = admission_system_events(h.agent.session())
  assert_eq(systems.length(), 1)
  assert_eq(admission_system_message(systems[0]).role, @llm.System)
  assert_eq(admission_system_message(systems[0]).content, [])
  assert_eq(systems[0].surface_op, Some(@session.Append))
}

///|
/// Source: `loop.spec.ts:652` — "keeps a later nonempty prompt ahead of history
/// after an initially empty assembly". Once the short-circuit is disposed, the
/// first nonempty prompt replaces the empty head in place — it does not append
/// after the history — and the request that carries it is a series start.
test "keeps a later nonempty prompt ahead of history after an initially empty assembly (loop.spec.ts:652)" {
  let h = admission_assembly_harness("a-empty-system-head")
  let dispose = h.prompt.on_assemble(h.host.ctx, fn(
    _assembly,
    _context,
    _next,
  ) {
    @system_prompt.PromptPresentation::empty()
  })
  h.send("first")
  let first_requests = h.plain_requests()
  assert_eq(first_requests.length(), 1)
  assert_eq(roles(first_requests[0].durable()), ["user"])
  let systems = admission_system_events(h.agent.session())
  assert_eq(systems.length(), 1)
  let head = systems[0]
  assert_eq(admission_system_message(head).content, [])
  assert_eq(head.surface_op, Some(@session.Append))
  match h.agent.session().surface().nodes() {
    Ok(nodes) => assert_eq(nodes[0], head.seq)
    Err(_) => abort("the surface must fold")
  }

  let _ = dispose()
  h.send("second")
  let requests = h.plain_requests()
  assert_eq(requests.length(), 2)
  assert_eq(requests[1].system_texts(), [@system_prompt.harness_identity_text])
  assert_eq(roles(requests[1].durable()), [
    "system", "user", "assistant", "user",
  ])
  let after = admission_system_events(h.agent.session())
  let replacement = after[after.length() - 1]
  assert_eq(replacement.surface_op, Some(@session.Replace(head.seq, head.seq)))
  assert_eq(replacement.source_event_seqs, Some([head.seq]))
  match h.agent.session().surface().nodes() {
    Ok(nodes) => assert_eq(nodes[0], replacement.seq)
    Err(_) => abort("the surface must fold")
  }
  assert_eq(admission_header_reasons(h.agent.session()), [
    @session.Initial,
    @session.Series,
  ])
}
