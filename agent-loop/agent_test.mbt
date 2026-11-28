// The `agent-loop` driver suite.
//
// `agent.ts` has no spec of its own: `loop.spec.ts`, `agent.spec.ts`,
// `cancel.spec.ts`, `interception.spec.ts`, `request-error.spec.ts`,
// `request-freeze.spec.ts`, `request-reconstruction.spec.ts` and the rest of
// the twelve `agent-loop` suites listed for the收口 stage all drive the
// `AgentLoop` SERVICE (`index.ts`), not this class. Those belong to stage 12.
//
// # Where the loop-level suites this stage does not port go
//
// The stage's input list also names `tests/tool-order.spec.ts` (4 cases:
// `:70`, `:82`, `:90`, `:98`). Every one of them is loop-level — each builds
// `ctx.plugin(AgentLoop, ...)` and creates its agent through
// `ctx.agentLoop.create(...)`, then reads the logged `request/header` through
// `foldRequestHeader(agent.session.snapshotEvents())`. The only piece that
// touches this class is the canonical tool ORDER reaching the header, and that
// order is produced by system-prompt's assembly and consumed by
// `build_request` (`agent.mbt`), which the suite below already exercises
// through the advertised `tool_names`. What the four cases uniquely assert is
// the `AgentLoop` service's config surface — `toolOrder` resolution, and the
// no-step turn a ghost `toolOrder` entry closes — none of which exists before
// stage 12. **Disposition: handed to stage 12 (DOD-19), which owns
// `loop.mbt` and the service-level harness these cases need.** They are
// recorded here rather than left unmentioned, so the stage-12 delivery can
// claim them against this note.
// What this suite pins is the driver's own observable contract — the turn and
// step machine, the request envelope, the inbox classification, and the error
// containment — cited to the `agent.ts` line that implements it, per the
// chain's rule that a part without a spec takes its provenance from the source
// it ports.
//
// # The harness
//
// The driver reads its host through `LoopDeps`, so the suite composes one
// directly: a session store, the projection registry holding the inbox unit,
// the system-prompt service, the tool registry, and a scripted `LlmSeam`. The
// LLM runtime (`llm-streaming`) is in no stage of this chain, which is why the
// seam exists at all; a scripted seam returning fixed chunk arrays is the
// closest thing to `MockAdapter` a synchronous driver can be given.

///|
/// The host's service vocabulary, so the context resolves the `systemPrompt`
/// dependency `ToolRuntime` reads at construction.
enum DriverService {
  Prompt(@system_prompt.SystemPrompt[DriverService])
  Tools(@tools.ToolRuntime[DriverService])
}

///|
/// A scripted language-model seam: one fixed response per call, in order.
struct ScriptedLlm {
  responses : Array[Array[@llm.StreamChunk]]
  cursor : Ref[Int]
  seen : Array[DriverRequest]
}

///|
/// What one dispatched request carried, as the suite observes it.
struct DriverRequest {
  provider : String
  model : String
  message_count : Int
  tool_names : Array[String]
  /// The text of every assistant message the request carried, so a case can
  /// assert what the model was actually shown.
  assistant_texts : Array[String]
  /// The text of every tool result the request carried, so a case can assert
  /// that a tool the model asked for reaches the *next* request — the half of
  /// `loop.spec.ts:497-504` that `message_count` alone cannot see.
  tool_result_texts : Array[String]
  /// The tool history the request carried: the active declarations plus one
  /// update per recorded developer message. `tool-updates.spec.ts:79` asserts
  /// the same fact through `toolHistory.updates.length`.
  tool_history_tools : Array[String]
  tool_history_updates : Int
  /// The block content of every developer-role message in the request.
  developer_blocks : Array[Array[@llm.ContentBlock]]
  /// How many runtime-context snapshots the request carried.
  runtime_context_messages : Int
}

///|
/// An empty script.
fn ScriptedLlm::new() -> ScriptedLlm {
  { responses: [], cursor: { val: 0, }, seen: [], }
}

///|
/// Queue one response for the next dispatch.
fn ScriptedLlm::push(
  self : ScriptedLlm,
  chunks : Array[@llm.StreamChunk],
) -> Unit {
  self.responses.push(chunks)
}

///|
/// The requests dispatched so far.
fn ScriptedLlm::seen(self : ScriptedLlm) -> Array[DriverRequest] {
  self.seen.copy()
}

///|
/// The seam this script drives.
fn ScriptedLlm::seam(self : ScriptedLlm) -> @agent_loop.LlmSeam {
  {
    prepare_call: fn(_config, _signal, _configure) { Ok(None) },
    stream: fn(request) {
      let assistant_texts : Array[String] = []
      let tool_result_texts : Array[String] = []
      let developer_blocks : Array[Array[@llm.ContentBlock]] = []
      let mut runtime_context_messages = 0
      for message in request.messages {
        if @agent_loop.is_runtime_context_message(message) {
          runtime_context_messages = runtime_context_messages + 1
        }
        if message.role is Developer {
          developer_blocks.push(message.content.copy())
        }
        for block in message.content {
          match block {
            @llm.Text(text) =>
              if message.role is Assistant {
                assistant_texts.push(text.text)
              } else if message.role is Tool {
                tool_result_texts.push(text.text)
              }
            _ => ()
          }
        }
      }
      self.seen.push({
        provider: request.provider,
        model: request.model,
        message_count: request.messages.length(),
        tool_names: match request.tools {
          Some(tools) => tools.map(fn(tool) { tool.name })
          None => []
        },
        assistant_texts,
        tool_result_texts,
        tool_history_tools: request.tool_history.tools.map(fn(tool) {
          tool.name
        }),
        tool_history_updates: request.tool_history.updates.length(),
        developer_blocks,
        runtime_context_messages,
      })
      let index = self.cursor.val
      self.cursor.val = index + 1
      if index < self.responses.length() {
        self.responses[index]
      } else {
        []
      }
    },
  }
}

///|
/// One text-only response. Source: the `textResponse` helper in
/// `agent-loop/tests/mock-adapter.ts`.
fn text_response(text : String) -> Array[@llm.StreamChunk] {
  [
    @llm.BlockStart(0, TextT),
    @llm.TextDelta(0, text),
    @llm.BlockEnd(0, @llm.Text({ text, })),
    @llm.Usage({
      input_tokens: 3,
      output_tokens: 4,
      total_tokens: None,
      cache_read_tokens: None,
      cache_write_tokens: None,
      reasoning_tokens: None,
    }),
    @llm.Finish(@llm.Stop, None),
  ]
}

///|
/// One response carrying a single tool call.
/// Source: `tool-calls.spec.ts:50-64` `multiCall`, reduced to one call.
fn tool_response(
  id : String,
  name : String,
  arguments : String,
) -> Array[@llm.StreamChunk] {
  [
    @llm.BlockStart(0, ToolCallT),
    @llm.ToolCallDelta(0, @llm.tool_call_id(id), Some(name), arguments),
    @llm.BlockEnd(
      0,
      @llm.ToolCall({ id: @llm.tool_call_id(id), name, arguments, }),
    ),
    @llm.Finish(@llm.ToolCalls, None),
  ]
}

///|
/// One response that hit the output ceiling.
fn max_tokens_response(text : String) -> Array[@llm.StreamChunk] {
  [
    @llm.BlockStart(0, TextT),
    @llm.TextDelta(0, text),
    @llm.BlockEnd(0, @llm.Text({ text, })),
    @llm.Finish(@llm.MaxTokens, None),
  ]
}

///|
/// Everything one driver test reads back.
struct DriverHarness {
  llm : ScriptedLlm
  inbox_projection : @session_projection.ProjectionHandle
  session : @session.Session
  agent : @agent.Agent[DriverService]
  driver : @agent_loop.ReactLoopAgent[DriverService]
  agents : @agent.AgentRegistry[DriverService]
  tools : @tools.ToolRuntime[DriverService]
  notes : Array[@agent.AgentNotification]
}

///|
/// The `systemPrompt` handle a context holds, or `None`.
fn driver_prompt_of(
  ctx : @cordis.Context[DriverService],
) -> @system_prompt.SystemPrompt[DriverService]? {
  @system_prompt.SystemPrompt::from_context(ctx, fn(service) {
    match service {
      Prompt(prompt) => Some(prompt)
      Tools(_) => None
    }
  })
}

///|
/// The `tools` handle a context holds.
fn driver_tools_of(
  ctx : @cordis.Context[DriverService],
) -> @tools.ToolRuntime[DriverService] {
  match
    @tools.ToolRuntime::from_context(ctx, fn(service) {
      match service {
        Tools(runtime) => Some(runtime)
        Prompt(_) => None
      }
    }) {
    Some(runtime) => runtime
    None => abort("this context does not resolve a tools service")
  }
}

///|
/// Unwrap a call the test expects to succeed.
fn[T, E] driver_ok(result : Result[T, E]) -> T {
  match result {
    Ok(value) => value
    Err(_) => abort("unexpected rejection")
  }
}

///|
/// Build one driver over a fresh session.
///
/// `options` are the agent handle's own route options — the driver resolves
/// its request from them (`agent.ts:513`).
fn driver_harness(
  options? : @agent.AgentOptions,
  tools_config? : @tools.ToolConfig,
  llm_seam? : @agent_loop.LlmSeam,
  turn_boundary_turn? : Int,
  read_inbox? : () -> Json raise,
) -> DriverHarness raise {
  let ctx : @cordis.Context[DriverService] = @cordis.Context::new()
  let prompt = driver_ok(@system_prompt.SystemPrompt::new(ctx))
  let _ = driver_ok(prompt.register(fn(prompt) { Prompt(prompt) }))
  let runtime = driver_ok(
    @tools.ToolRuntime::new(ctx, driver_prompt_of, config?=tools_config),
  )
  let _ = driver_ok(runtime.register_service(fn(runtime) { Tools(runtime) }))
  let tools = driver_tools_of(ctx)
  let store = @session.SessionStore::new()
  let id = @session.session_id("driver")
  let session = store.create(id~)
  let projections = @session_projection.SessionProjectionRegistry::new(
    ctx, store,
  )
  // Admission reads the committed `systemSections` projection; an assembly
  // carrying its Session derives its system updates from it.
  let _ = driver_ok(prompt.register_admission(projections))
  // The agent service owns the turn-boundary registration the driver reads its
  // resume anchor from (`agent.ts:108` `agents.turnBoundaryOf`).
  let agents = @agent.AgentRegistry::new(ctx)
  let _ = agents.install_turn_boundary(projections)
  // A resume anchor is seeded by the turn it names: the real definition folds
  // `turn/start` into `lastTurn`.
  match turn_boundary_turn {
    None => ()
    Some(last_turn) => {
      let _ = session.append(TurnStart({ turn: last_turn, }))
    }
  }
  let inbox_projection = projections.register(
    @agent_loop.inbox_projection_definition(),
  )
  let options = options.unwrap_or(@agent.AgentOptions::none())
  // The driver captures its route from the agent's model; with no recorded
  // selection the options are the fallback.
  let model = @agent.agent_model(
    fn() { @agent.model_selection_initial_state() },
    session,
    options,
  )
  // The loop always mounts an agent under its own scope (`scope_of` is the
  // tool admission key `pre_step` resolves through); the harness does the same.
  let scope = driver_ok(@scope.create_scope(ctx, @scope.ScopeKey::new()))
  let agent = @agent.Agent::new(
    id~,
    session~,
    ctx=scope.ctx(),
    options~,
    model~,
  )
  let llm = ScriptedLlm::new()
  let notes : Array[@agent.AgentNotification] = []
  let _ = agents.on_notification(
    fn(_agent, notification) {
      notes.push(notification)
      Ok(())
    },
    ctx,
  )
  let deps : @agent_loop.LoopDeps[DriverService] = {
    llm: llm_seam.unwrap_or(llm.seam()),
    agents,
    system_prompt: prompt,
    read_inbox: read_inbox.unwrap_or(fn() raise {
      inbox_projection.state_of(session)
    }),
    store,
    tools,
    max_parallel_tool_calls: @agent_loop.default_max_parallel_tool_calls,
    warning_sink: fn(_message) { () },
  }
  let driver = @agent_loop.ReactLoopAgent::new(agent, deps)
  { llm, inbox_projection, session, agent, driver, agents, tools, notes, }
}

///|
/// The route options a driver test uses.
fn mock_options() -> @agent.AgentOptions {
  {
    ..@agent.AgentOptions::none(),
    provider: Some("mock"),
    model: Some("mock"),
  }
}

///|
/// Queue one prompt and drain the driver inside the initiator boundary the
/// tool scheduler resolves through.
fn followup(harness : DriverHarness, text : String) -> Unit raise {
  harness.agents.with_initiator(harness.agent, fn() raise {
    harness.driver.followup(user_message(text))
  })
}

///|
/// The durable event type names of one session, in log order.
fn event_types(session : @session.Session) -> Array[String] {
  session.snapshot_events().map(fn(event) { event.event_type() })
}

///|
/// The closing reason of the last turn.
fn turn_end_reason(session : @session.Session) -> @session.TurnEndReason? {
  let ends : Array[@session.TurnEndReason] = []
  for event in session.snapshot_events() {
    match event.data {
      TurnEnd(data) => ends.push(data.reason)
      _ => ()
    }
  }
  if ends.length() == 0 {
    None
  } else {
    Some(ends[ends.length() - 1])
  }
}

///|
/// The roles of the model-facing history.
fn driver_roles(session : @session.Session) -> Array[String] raise {
  roles(session.derive_messages())
}

///|
/// Source: `agent.ts:226-239` — one turn walks its steps and closes itself.
test "a text turn opens and closes its boundaries (agent.ts:270)" {
  let harness = driver_harness(options=mock_options())
  harness.llm.push(text_response("hello"))
  followup(harness, "go")
  // The queue write, then the turn, then the claim's own durable splice, then
  // the step: the system-prompt commit precedes the admitted input, and the
  // request envelope is logged once the admitted surface is known.
  assert_eq(event_types(harness.session), [
    "agent/inbox/spliced", "turn/start", "agent/inbox/spliced", "step/start", "system/message",
    "user/message", "request/header", "request/context", "assistant/message", "step/end",
    "turn/end",
  ])
  assert_eq(driver_roles(harness.session), ["system", "user", "assistant"])
  assert_eq(harness.driver.status(), @agent.Idle)
  assert_eq(turn_end_reason(harness.session), Some(@session.Completed))
}

///|
/// Source: `agent.ts:571-582` — the first request logs `initial`, an unchanged
/// repeat logs nothing, and `request/context` is appended only on a change.
test "logs the request header once and repeats it only on a change (agent.ts:571)" {
  let harness = driver_harness(options=mock_options())
  harness.llm.push(text_response("one"))
  harness.llm.push(text_response("two"))
  followup(harness, "first")
  followup(harness, "second")
  let headers : Array[@session.RequestHeaderReason] = []
  for event in harness.session.snapshot_events() {
    match event.data {
      RequestHeader(data) => headers.push(data.reason)
      _ => ()
    }
  }
  assert_eq(headers, [@session.Initial])
  let seen = harness.llm.seen()
  assert_eq(seen[0].provider, "mock")
  assert_eq(seen[0].model, "mock")
  // One system message (the prompt commit) plus the admitted user message.
  assert_eq(seen[0].message_count, 2)
  assert_eq(seen[0].tool_names, [])
  let contexts = harness.session
    .snapshot_events()
    .filter(fn(event) {
      match event.data {
        RequestContextRecord(_) => true
        _ => false
      }
    })
  assert_eq(contexts.length(), 1)
  assert_eq(harness.llm.seen().length(), 2)
}

///|
/// Source: `agent.ts:536-538` — a route-less agent fails at the turn boundary
/// rather than dispatching.
test "fails the turn when the agent declares no route (agent.ts:536)" {
  let harness = driver_harness()
  harness.llm.push(text_response("never sent"))
  followup(harness, "go")
  assert_eq(harness.llm.seen().length(), 0)
  match turn_end_reason(harness.session) {
    Some(@session.Error(failure)) => assert_eq(failure.code, "NO_ROUTE")
    reason => {
      let _ = reason
      abort("expected an error turn ending")
    }
  }
}

///|
/// Source: `agent.ts:625-633` — an `agent/request` listener may not move the
/// route the step preparation fixed.
test "rejects an agent/request route change after step preparation (agent.ts:625)" {
  let harness = driver_harness(options=mock_options())
  let _ = harness.agents.on_request(
    fn(_agent, _payload, next) { { ..next(), provider: "other", } },
    harness.agent.ctx(),
  )
  followup(harness, "go")
  match turn_end_reason(harness.session) {
    Some(@session.Error(failure)) => assert_eq(failure.code, "REQUEST_ROUTE")
    reason => {
      let _ = reason
      abort("expected an error turn ending")
    }
  }
}

///|
/// Source: `agent.ts:487-493` — a step whose message carries tool calls runs
/// them and opens another step in the same turn.
test "runs a tool call and continues the same turn (agent.ts:487)" {
  let harness = driver_harness(options=mock_options())
  let _ = driver_ok(
    harness.tools.register(
      @tools.define_content_tool_fixture({
        name: "echo",
        description: "echo",
        parameters: Json::object({}),
        timeout_ms: None,
        is_concurrency_safe: Some(fn(_arguments) { true }),
        present_call: None,
        present_result: None,
        finalize_content: None,
        execute: fn(_arguments, _exec) { [@llm.Text({ text: "echoed", })] },
      }),
    ),
  )
  harness.llm.push(tool_response("c1", "echo", "{}"))
  harness.llm.push(text_response("done"))
  followup(harness, "go")
  let kinds = event_types(harness.session)
  assert_eq(kinds.filter(fn(kind) { kind == "tool/call" }).length(), 1)
  assert_eq(kinds.filter(fn(kind) { kind == "tool/result" }).length(), 1)
  // Two steps, one turn: the tool result reopens the step boundary.
  assert_eq(kinds.filter(fn(kind) { kind == "step/start" }).length(), 2)
  assert_eq(kinds.filter(fn(kind) { kind == "turn/start" }).length(), 1)
  assert_eq(kinds.filter(fn(kind) { kind == "turn/end" }).length(), 1)
  assert_eq(turn_end_reason(harness.session), Some(@session.Completed))
  // The advertised schema reaches the request: the registered tool is named.
  assert_eq(harness.llm.seen()[0].tool_names, ["echo"])
  assert_eq(driver_roles(harness.session), [
    "system", "user", "assistant", "tool", "assistant",
  ])
}

///|
/// Source: `agent.ts:305-311` — max-tokens is sticky: a later step that
/// completes normally must not downgrade the turn outcome.
test "keeps max-tokens sticky across a later completed step (agent.ts:311)" {
  let harness = driver_harness(options=mock_options())
  let _ = driver_ok(
    harness.tools.register(
      @tools.define_content_tool_fixture({
        name: "echo",
        description: "echo",
        parameters: Json::object({}),
        timeout_ms: None,
        is_concurrency_safe: Some(fn(_arguments) { true }),
        present_call: None,
        present_result: None,
        finalize_content: None,
        execute: fn(_arguments, _exec) { [@llm.Text({ text: "echoed", })] },
      }),
    ),
  )
  harness.llm.push(tool_response("c1", "echo", "{}"))
  harness.llm.push(max_tokens_response("cut off"))
  followup(harness, "go")
  assert_eq(turn_end_reason(harness.session), Some(@session.MaxTokens))
}

///|
/// Source: `agent.ts:119-126` — a phase change publishes `agent/status` only
/// when the externally visible status actually differs.
test "publishes one status transition per turn (agent.ts:119)" {
  let harness = driver_harness(options=mock_options())
  harness.llm.push(text_response("done"))
  followup(harness, "go")
  let statuses : Array[@agent.AgentStatus] = []
  for note in harness.notes {
    match note {
      Status(status) => statuses.push(status)
      _ => ()
    }
  }
  assert_eq(statuses, [@agent.Running, @agent.Idle])
  assert_eq(harness.driver.status(), @agent.Idle)
}

///|
/// Source: `agent.ts:316-320` — a step that ends the turn runs the serial
/// `agent/turn-stopping` notification before the boundary closes.
test "notifies turn-stopping before closing a turn (agent.ts:317)" {
  let harness = driver_harness(options=mock_options())
  let stopping : Array[Int] = []
  let _ = harness.agents.on_serial(
    fn(_agent, event) {
      match event {
        TurnStopping(turn, _) => stopping.push(turn)
        Created(_) => ()
      }
      Ok(())
    },
    harness.agent.ctx(),
  )
  harness.llm.push(text_response("done"))
  followup(harness, "go")
  assert_eq(stopping, [1])
}

///|
/// Source: `agent.ts:298-301` — "a removed waking message or an enter decision
/// rewritten to empty still owns the initial turn boundary, but it spends no
/// model call": the turn ends completed without opening a step.
///
/// The branch is reached by an `enter` decision that admits nothing, which is
/// the shape the source names. An earlier revision of this case reached the
/// *reject* branch instead and said so in a comment, which left `:298-301`
/// uncovered at this level; the loop suite has the sibling case for
/// `:291-293`.
test "closes a no-step turn when the initial decision admits nothing (agent.ts:298)" {
  let harness = driver_harness(options=mock_options())
  harness.llm.push(text_response("never sent"))
  harness.agents.with_initiator(harness.agent, fn() raise {
    let _ = harness.agents.on_pre_step(
      fn(_agent, _payload, _next) {
        @agent.Enter({ messages: [], starts_request_series: false, })
      },
      harness.agent.ctx(),
    )
    harness.driver.followup(user_message("go"))
  })
  assert_eq(harness.llm.seen().length(), 0)
  assert_eq(turn_end_reason(harness.session), Some(@session.Completed))
  let kinds = event_types(harness.session)
  assert_eq(kinds.filter(fn(kind) { kind == "step/start" }).length(), 0)
  assert_eq(kinds.filter(fn(kind) { kind == "turn/end" }).length(), 1)
}

///|
/// Source: `agent.ts:128-135` — waking input cannot join an aborted activity,
/// so it is reclassified to the next turn before the insertion, latched, and
/// replayed once the aborted turn converges.
test "reclassifies a wake for an aborted activity to the next turn (agent.ts:131)" {
  let harness = driver_harness(options=mock_options())
  let _ = driver_ok(
    harness.tools.register(
      @tools.define_content_tool_fixture({
        name: "echo",
        description: "echo",
        parameters: Json::object({}),
        timeout_ms: None,
        is_concurrency_safe: Some(fn(_arguments) { true }),
        present_call: None,
        present_result: None,
        finalize_content: None,
        execute: fn(_arguments, _exec) { [@llm.Text({ text: "echoed", })] },
      }),
    ),
  )
  // The tool's result listener aborts the turn and, from inside the same
  // running phase, queues a wake. A waking message cannot join an aborted
  // activity, so it is parked for the NEXT turn and replayed at convergence.
  let _ = harness.tools.register_post_execute(fn(pair, next) raise {
    let decision = next()
    if pair.0.call_id.value == "c1" {
      harness.driver.cancel(@session.User)
      harness.driver.steer(user_message("late"))
    }
    decision
  })
  harness.llm.push(tool_response("c1", "echo", "{}"))
  harness.llm.push(text_response("late reply"))
  followup(harness, "go")
  let kinds = event_types(harness.session)
  assert_eq(kinds.filter(fn(kind) { kind == "turn/start" }).length(), 2)
  assert_eq(kinds.filter(fn(kind) { kind == "turn/end" }).length(), 2)
  let texts : Array[String] = []
  for event in harness.session.snapshot_events() {
    match event.data {
      UserMessage(message) =>
        match first_text(message) {
          Some(text) => texts.push(text)
          None => ()
        }
      _ => ()
    }
  }
  assert_eq(texts, ["go", "late"])
}

///|
/// Source: `agent.ts:149-155` — a plain cancel durably clears the queue, while
/// `keepInbox` leaves it alone.
test "cancel clears the inbox unless it is kept (agent.ts:149)" {
  let harness = driver_harness(options=mock_options())
  harness.agents.with_initiator(harness.agent, fn() raise {
    harness.driver.inject(user_message("parked"))
  })
  let inbox = @agent_loop.ReactLoopInbox::new(
    fn() raise { harness.inbox_projection.state_of(harness.session) },
    harness.session,
    @agent.agent_events(harness.agents, harness.agent),
  )
  assert_eq(inbox.next_step().length(), 1)
  harness.agents.with_initiator(harness.agent, fn() raise {
    harness.driver.cancel(@session.User, options={ keep_inbox: true, })
  })
  assert_eq(inbox.next_step().length(), 1)
  harness.agents.with_initiator(harness.agent, fn() raise {
    harness.driver.cancel(@session.User)
  })
  assert_eq(inbox.next_step().length(), 0)
  assert_eq(inbox.next_turn().length(), 0)
}

///|
/// Source: `agent.ts:63-69` — adapter-derived config fields are removed before
/// plugins propose the next request.
test "drops adapter-derived config fields from a proposal (agent.ts:63)" {
  let header : @session.EpochHeader = {
    config: {
      provider: "mock",
      model: "mock",
      reasoning_effort: Some(@llm.reasoning_effort_id("high")),
      temperature: None,
      max_tokens: Some(64),
      stop: None,
    },
    adapter_defaults: Some({ reasoning_effort: true, max_tokens: true, }),
    tools: None,
  }
  let proposal = @agent_loop.request_proposal(header)
  assert_true(proposal.reasoning_effort is None)
  assert_true(proposal.max_tokens is None)
  assert_eq(proposal.provider, "mock")
  // Without adapter defaults the config passes through untouched.
  let plain : @session.EpochHeader = { ..header, adapter_defaults: None, }
  let kept = @agent_loop.request_proposal(plain)
  assert_eq(kept.reasoning_effort, header.config.reasoning_effort)
  assert_eq(kept.max_tokens, Some(64))
}

///|
/// One response whose adapter reported a terminal failure.
/// Source: `agent.ts:444-465` — the `error` / `aborted` finish arms.
fn error_response(failure : @llm.LlmFailure) -> Array[@llm.StreamChunk] {
  [@llm.Finish(@llm.Error(failure), None)]
}

///|
/// One failure fact a scripted adapter reports.
fn stream_failure(message : String, code : String) -> @llm.LlmFailure {
  {
    message,
    code,
    status: None,
    provider_retry_after_ms: None,
    request_id: None,
    offload_images: None,
  }
}

///|
/// Source: `agent.ts:449-464` — a terminal finish is offered to the
/// `agent/request-error` waterfall, and a `retry` answer reopens the attempt
/// rather than ending the turn.
test "retries an attempt the request-error waterfall accepts (agent.ts:461)" {
  let harness = driver_harness(options=mock_options())
  let offered : Array[String] = []
  let _ = harness.agents.on_request_error(
    fn(_agent, payload, _next) {
      offered.push(payload.failure.code)
      Some(Retry)
    },
    harness.agent.ctx(),
  )
  harness.llm.push(
    error_response(stream_failure("provider hiccup", "PROVIDER")),
  )
  harness.llm.push(text_response("recovered"))
  followup(harness, "go")
  assert_eq(offered, ["PROVIDER"])
  assert_eq(harness.llm.seen().length(), 2)
  assert_eq(turn_end_reason(harness.session), Some(@session.Completed))
  // The spent attempt is still durable: the retry did not erase what failed.
  let kinds = event_types(harness.session)
  assert_eq(kinds.filter(fn(kind) { kind == "assistant/attempt" }).length(), 1)
  assert_eq(kinds.filter(fn(kind) { kind == "assistant/message" }).length(), 1)
}

///|
/// Source: `agent.ts:461-463` — without a `retry` answer the turn ends on the
/// adapter's own failure facts.
test "ends the turn on the reported failure when nothing retries (agent.ts:462)" {
  let harness = driver_harness(options=mock_options())
  harness.llm.push(
    error_response(stream_failure("provider hiccup", "PROVIDER")),
  )
  followup(harness, "go")
  match turn_end_reason(harness.session) {
    Some(@session.Error(failure)) => {
      assert_eq(failure.code, "PROVIDER")
      assert_eq(failure.message, "provider hiccup")
    }
    _ => abort("expected the adapter failure to end the turn")
  }
}

///|
/// Source: `agent.ts:400-401` — a stream that fails before the attempt opens
/// is reraised as-is, reported at the driver boundary, and ends the turn with
/// its own facts.
///
/// `:403-421`'s interrupted-prefix settlement is deleted in this port; the
/// module header records why nothing can fail a started attempt here.
test "ends the turn when the stream fails before the attempt starts (agent.ts:401)" {
  let failing : @agent_loop.LlmSeam = {
    prepare_call: fn(_config, _signal, _configure) { Ok(None) },
    stream: fn(_request) raise {
      raise @llm.harness_error("stream exploded", "STREAM_FAILED")
    },
  }
  let harness = driver_harness(options=mock_options(), llm_seam=failing)
  followup(harness, "go")
  match turn_end_reason(harness.session) {
    Some(@session.Error(failure)) => {
      assert_eq(failure.code, "STREAM_FAILED")
      assert_eq(failure.message, "stream exploded")
    }
    _ => abort("expected the stream failure to end the turn")
  }
  let kinds = event_types(harness.session)
  assert_eq(kinds.filter(fn(kind) { kind == "assistant/message" }).length(), 0)
  assert_eq(kinds.filter(fn(kind) { kind == "assistant/attempt" }).length(), 0)
}

///|
/// Source: `agent.ts:157-178` — a maintenance job runs while no model turn is
/// active, and the phase returns to idle when it is done.
test "runs a maintenance job inline and returns to idle (agent.ts:157)" {
  let harness = driver_harness(options=mock_options())
  let order : Array[String] = []
  harness.driver.run_maintenance(fn(_signal) { order.push("job") })
  order.push("after")
  assert_eq(order, ["job", "after"])
  assert_eq(harness.driver.status(), @agent.Idle)
  // Maintenance is NOT externally running: `status` maps both `idle` and
  // `maintenance` to `idle` (`agent.ts:114-116`), so the phase change
  // publishes no transition at all.
  let statuses : Array[@agent.AgentStatus] = []
  for note in harness.notes {
    match note {
      Status(status) => statuses.push(status)
      _ => ()
    }
  }
  assert_eq(statuses, [])
}

///|
/// Source: `agent.ts:108-109` — the driver resumes its turn counter from the
/// durable turn-boundary cell rather than restarting at zero.
test "resumes the turn counter from the turn-boundary cell (agent.ts:108)" {
  let harness = driver_harness(options=mock_options(), turn_boundary_turn=7)
  harness.llm.push(text_response("done"))
  followup(harness, "go")
  let turns : Array[Int] = []
  for event in harness.session.snapshot_events() {
    match event.data {
      TurnStart(data) => turns.push(data.turn)
      _ => ()
    }
  }
  // The seeded `turn/start` is the anchor; the driver opens the next turn.
  assert_eq(turns, [7, 8])
}

///|
/// Source: `agent.ts:211-216` — `whenIdle` is the identity for a synchronous
/// driver, and the handle accessor hands back the Agent the driver owns.
test "exposes the handle it drives and quiesces immediately (agent.ts:211)" {
  let harness = driver_harness(options=mock_options())
  harness.driver.when_idle()
  assert_eq(harness.driver.handle().id(), harness.agent.id())
  assert_eq(harness.driver.session().id().value, "driver")
  assert_false(harness.driver.handle().status() == @agent.Running)
}

///|
/// Source: `agent.ts:158` — a maintenance job cannot start while a turn owns
/// the driver.
test "refuses maintenance while a turn is running (agent.ts:158)" {
  let harness = driver_harness(options=mock_options())
  let _ = driver_ok(
    harness.tools.register(
      @tools.define_content_tool_fixture({
        name: "echo",
        description: "echo",
        parameters: Json::object({}),
        timeout_ms: None,
        is_concurrency_safe: Some(fn(_arguments) { true }),
        present_call: None,
        present_result: None,
        finalize_content: None,
        execute: fn(_arguments, _exec) { [@llm.Text({ text: "echoed", })] },
      }),
    ),
  )
  let refused : Ref[Bool] = { val: false, }
  let _ = harness.tools.register_post_execute(fn(pair, next) raise {
    let decision = next()
    if pair.0.call_id.value == "c1" {
      // The phase is running here, so the guard rejects the job with the
      // driver's own BUSY failure.
      let attempted = try {
        harness.driver.run_maintenance(fn(_signal) { () })
        false
      } catch {
        _ => true
      }
      refused.val = attempted
    }
    decision
  })
  harness.llm.push(tool_response("c1", "echo", "{}"))
  harness.llm.push(text_response("done"))
  followup(harness, "go")
  assert_true(refused.val)
}

///|
/// Source: `agent.ts:336` — a contained failure is reported on the agent's own
/// notification bus before the driver re-raises it.
test "reports a contained failure on the error notification (agent.ts:336)" {
  let failing : @agent_loop.LlmSeam = {
    prepare_call: fn(_config, _signal, _configure) { Ok(None) },
    stream: fn(_request) raise {
      raise @llm.harness_error("stream exploded", "STREAM_FAILED")
    },
  }
  let harness = driver_harness(options=mock_options(), llm_seam=failing)
  followup(harness, "go")
  let reported : Array[(Int, Int, String)] = []
  for note in harness.notes {
    match note {
      Error(turn, step, message) => reported.push((turn, step, message))
      _ => ()
    }
  }
  assert_eq(reported.length(), 1)
  assert_eq(reported[0].0, 1)
  assert_true(reported[0].2.contains("stream exploded"))
}

///|
/// Source: `agent.ts:63-69` — with adapter defaults declared but NOT set, the
/// persisted values survive the proposal untouched.
test "keeps persisted config values an adapter did not default (agent.ts:66)" {
  let header : @session.EpochHeader = {
    config: {
      provider: "mock",
      model: "mock",
      reasoning_effort: Some(@llm.reasoning_effort_id("high")),
      temperature: None,
      max_tokens: Some(64),
      stop: None,
    },
    adapter_defaults: Some({ reasoning_effort: false, max_tokens: false, }),
    tools: None,
  }
  let proposal = @agent_loop.request_proposal(header)
  assert_eq(proposal.reasoning_effort, header.config.reasoning_effort)
  assert_eq(proposal.max_tokens, Some(64))
}

///|
/// Install a listener that cancels the driver from the assistant-stream
/// notification bus, the reachable path a mid-stream abort takes.
///
/// The listener type is `(Agent[V], AgentNotification) -> Result[Unit, String]`
/// (`agent/events.mbt:117`), so it cannot declare `raise`; the `try`/`catch`
/// contains the failure `ReactLoopAgent::cancel` declares and leaves the
/// notification contained, exactly as the bus's own policy requires.
/// Source: `cancel.spec.ts:537-541` — `ctx.on('agent/assistant-stream', ...)`
/// calling `agent.cancel({ kind: 'user' })`.
fn cancel_on_frame(
  harness : DriverHarness,
  when : (@llm.StreamChunk) -> Bool,
) -> Unit {
  let _ = harness.agents.on_notification(
    fn(_agent, notification) {
      match notification {
        AssistantStream(Chunk(frame)) =>
          if when(frame.chunk) {
            harness.driver.cancel(@session.User) catch {
              _ => ()
            }
          }
        _ => ()
      }
      Ok(())
    },
    harness.agent.ctx(),
  )
}

///|
/// Every `assistant/message` event of one session, in log order.
fn assistant_messages(
  session : @session.Session,
) -> Array[@session.AssistantMessageData] {
  let messages : Array[@session.AssistantMessageData] = []
  for event in session.snapshot_events() {
    match event.data {
      AssistantMessage(data) => messages.push(data)
      _ => ()
    }
  }
  messages
}

///|
/// The index of the first event of one kind, or `-1`.
fn index_of_type(session : @session.Session, kind : String) -> Int {
  let types = event_types(session)
  for index = 0; index < types.length(); index = index + 1 {
    if types[index] == kind {
      return index
    }
  }
  -1
}

///|
/// Source: `cancel.spec.ts:484` — the prefix the user watched stream is
/// committed as the step's message, carrying the truncation marker and the
/// exact embedded stream that delivered it, and the next request derives it.
///
/// The spec's `MockAdapter('hang', ...)` interleaves a real timer between
/// chunks; a synchronous seam delivers the whole chunk array at once, so the
/// abort is driven from the frame the prefix completes on — the same boundary
/// `signal.throwIfAborted()` checks (`agent.ts:399`).
test "cancel mid-stream finalizes the streamed prefix onto the surface (cancel.spec.ts:484)" {
  let harness = driver_harness(options=mock_options())
  harness.llm.push([
    @llm.BlockStart(0, TextT),
    @llm.TextDelta(0, "partial"),
    @llm.BlockEnd(0, @llm.Text({ text: "partial", })),
    @llm.Finish(@llm.Stop, None),
  ])
  harness.llm.push(text_response("after"))
  cancel_on_frame(harness, fn(chunk) {
    match chunk {
      @llm.BlockEnd(_, _) => true
      _ => false
    }
  })
  followup(harness, "go")

  let messages = assistant_messages(harness.session)
  assert_eq(messages.length(), 1)
  assert_eq(messages[0].message.content, [@llm.Text({ text: "partial", })])
  assert_true(messages[0].interrupted)
  // The exact embedded stream that delivered the prefix.
  let deltas : Array[String] = []
  for timed in @llm.expand_assistant_stream(messages[0].stream) {
    match timed.chunk {
      @llm.TextDelta(_, text) => deltas.push(text)
      _ => ()
    }
  }
  assert_eq(deltas, ["partial"])
  // The commit is an append, so it cites no replaced source event.
  let event = harness.session.snapshot_events()[index_of_type(
      harness.session,
      "assistant/message",
    )]
  assert_true(event.source_event_seqs is None)
  assert_true(event.surface_op is Some(Append))
  assert_true(
    index_of_type(harness.session, "assistant/message") <
    index_of_type(harness.session, "step/end"),
  )
  assert_true(
    index_of_type(harness.session, "step/end") <
    index_of_type(harness.session, "turn/end"),
  )

  // The finalized prefix reaches the model-visible history, so the next request
  // carries it: the model sees what the user saw.
  followup(harness, "continue")
  let seen = harness.llm.seen()
  assert_eq(seen.length(), 2)
  assert_true(seen[1].assistant_texts.contains("partial"))
}

///|
/// Source: `cancel.spec.ts:520` — a cancellation that races the final stream
/// chunk still retains the terminal replay state, and the session restores.
test "retains terminal replay state when cancellation races the final stream chunk (cancel.spec.ts:520)" {
  let harness = driver_harness(options=mock_options())
  harness.llm.push([
    @llm.BlockStart(0, TextT),
    @llm.TextDelta(0, "complete"),
    @llm.BlockEnd(0, @llm.Text({ text: "complete", })),
    @llm.Finish(
      @llm.Stop,
      Some({ response: "response", blocks: Some(["text-meta"]), }),
    ),
  ])
  // Abort ON the terminal chunk, so the assembler has already recorded the
  // finish envelope when the signal flips.
  cancel_on_frame(harness, fn(chunk) {
    match chunk {
      @llm.Finish(_, _) => true
      _ => false
    }
  })
  followup(harness, "go")

  let messages = assistant_messages(harness.session)
  assert_eq(messages.length(), 1)
  assert_true(messages[0].interrupted)
  assert_eq(
    messages[0].message.source,
    @llm.Model("mock", "mock", Some("response")),
  )
  // The committed log restores without repair.
  // `Session::from_restore` raises on a log it cannot repair, so reaching the
  // next statement IS the assertion.
  let restored = @session.Session::from_restore(
    harness.session.id(),
    harness.session.snapshot_events(),
    harness.session.header,
    harness.session.inherited_event_count,
    @session.Detached,
  ) catch {
    error => {
      let _ = error
      abort("the committed log must restore without repair")
    }
  }
  // The restored session derives the same interrupted prefix from its own log.
  let restored_texts : Array[String] = []
  for message in restored.derive_messages() {
    if message.role is Assistant {
      for block in message.content {
        match block {
          @llm.Text(text) => restored_texts.push(text.text)
          _ => ()
        }
      }
    }
  }
  assert_eq(restored_texts, ["complete"])
}

///|
/// Source: `agent.ts:422-426` — an aborted attempt with NO visible prefix still
/// falls back to the compact `assistant/attempt` record rather than committing
/// an empty message.
test "settles an aborted attempt with no visible prefix as an attempt (agent.ts:422)" {
  let harness = driver_harness(options=mock_options())
  harness.llm.push([
    @llm.BlockStart(0, TextT),
    @llm.TextDelta(0, "   "),
    @llm.Finish(@llm.Stop, None),
  ])
  cancel_on_frame(harness, fn(chunk) {
    match chunk {
      @llm.TextDelta(_, _) => true
      _ => false
    }
  })
  followup(harness, "go")
  assert_eq(assistant_messages(harness.session).length(), 0)
  let kinds = event_types(harness.session)
  assert_eq(kinds.filter(fn(kind) { kind == "assistant/attempt" }).length(), 1)
}

///|
/// Source: `input-lifecycle.spec.ts:44` — "cancellation still aborts the
/// running request when queue clearing fails". The port's inbox reader is a
/// seam, so the failure is injected there: the clear refuses, the running
/// activity is still aborted, and the refusal reaches the canceller.
test "cancel aborts the running request when queue clearing fails (input-lifecycle.spec.ts:44)" {
  let failing : Ref[Bool] = { val: false, }
  let delegate : Ref[(() -> Json raise)?] = { val: None, }
  let harness = driver_harness(options=mock_options(), read_inbox=fn() raise {
    if failing.val {
      raise @llm.harness_error("injected queue clear failure", "INBOX")
    }
    match delegate.val {
      Some(read) => read()
      None =>
        raise @session_projection.ProjectionError::Rejected(
          "inbox reader not bound",
        )
    }
  })
  delegate.val = Some(fn() raise {
    harness.inbox_projection.state_of(harness.session)
  })
  let failures : Array[String] = []
  let queued = user_message("queued")
  let _ = harness.agents.on_notification(
    fn(_subject, notification) {
      match notification {
        @agent.AssistantStream(@agent.Chunk(_)) => {
          harness.driver.followup(queued) catch {
            error => failures.push(@llm.error_chain(error))
          }
          failing.val = true
          harness.driver.cancel(
            @session.User,
            options=@agent.CancelOptions::discard_inbox(),
          ) catch {
            error => failures.push(@llm.error_chain(error))
          }
        }
        _ => ()
      }
      Ok(())
    },
    harness.agent.ctx(),
  )
  harness.llm.push([
    @llm.BlockStart(0, TextT),
    @llm.TextDelta(0, "half a thought"),
  ])
  followup(harness, "go")
  // The clear refused — once for `next-step` — and no removal was committed,
  // so the queued turn survived.
  assert_true(
    failures.any(fn(message) {
      message.contains("injected queue clear failure")
    }),
  )
  let mut queued_seq = -1
  for event in harness.session.snapshot_events() {
    match event.data {
      @session.AgentInboxSpliced(data) =>
        for message in data.inserted {
          if message.id == queued.id {
            queued_seq = event.seq.value
          }
        }
      _ => ()
    }
  }
  assert_true(queued_seq >= 0)
  let removals = harness.session
    .snapshot_events()
    .filter(fn(event) {
      match event.data {
        @session.AgentInboxSpliced(data) =>
          event.seq.value > queued_seq &&
          data.target is @session.NextTurn &&
          data.removed_count is Some(_)
        _ => false
      }
    })
  assert_eq(removals.length(), 0)
  // Aborting happened before the refusal reached the caller: the turn closes
  // as a user cancellation, not a failure.
  assert_true(
    match turn_end_reason(harness.session) {
      Some(@session.Aborted(@session.Cause(@session.User))) => true
      _ => false
    },
  )
}

///|
/// Source: `cancel.spec.ts:335` — "does not start an idle Agent after disposal
/// begins". A wake raised from a teardown listener must not open a turn over
/// the session being released.
test "ignores a wake raised during disposal (cancel.spec.ts:335)" {
  let harness = driver_harness(options=mock_options())
  harness.driver.end_lifetime()
  assert_true(harness.driver.lifetime_ended())
  harness.llm.push(text_response("late reply"))
  followup(harness, "late wake")
  assert_false(event_types(harness.session).contains("turn/start"))
  assert_false(event_types(harness.session).contains("request/header"))
  assert_eq(driver_roles(harness.session), [])
}
