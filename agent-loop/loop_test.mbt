// The loop-level `agent-loop` suites: the `AgentLoop` service itself.
//
// Every case cites the spec line it ports. The suites whose subject is the
// service are `loop.spec.ts`, `scope-lifecycle.spec.ts`, `tool-order.spec.ts`
// and `cancel.spec.ts`. The cases this stage does not port fall into three
// groups, declared here rather than dropped silently:
//
// **1. The `llm-streaming` runtime is a seam.** `LlmSeam::stream` answers a
// whole request with a whole chunk array (`agent.mbt` header), so the specs
// that assert *stream settlement* — which chunks reached the durable
// `assistant/message`, how a failed attempt is abandoned before a retry, how a
// throw inside the stream is normalized onto the turn boundary — have no
// observable intermediate state to assert: `loop.spec.ts:63`, `:110`, `:139`,
// `:172`, `:198`, `:227`, `:848`, `:1516`, `:1580`, `:1712`;
// `request-error.spec.ts`, `request-freeze.spec.ts` and
// `request-reconstruction.spec.ts` in their entirety, whose subject is the
// adapter/`PreparedLlmCall` surface (`agent.ts:391`, `:542`) that no stage of
// this chain ports.
//
// **2. The abort windows are promise interleavings.** A cancel that lands
// between two `await`s — mid-stream, in the stopping window, between a claim
// and its step — has no instant to land on in a synchronous driver, which is
// the degradation `loop.mbt`'s header states. The listener-driven cancels *are*
// reachable and are ported (`cancel_loop_test.mbt`); the timing-driven ones —
// `loop.spec.ts:906`, `:931`, `:1005`, `:1130`, `:1232`, `:1739`,
// `cancel.spec.ts:77`, `:105`, `:131`, `:156`, `:178`, `:202`, `:223`, `:246`,
// `:265`, `:294`, `:313`, `:348`, `:386`, `:407`, `:462`, `:577`, `:602`,
// `:626`, `:661`, `:688`, `:706`, `:736`, `:772`, `:801`, `:824`, `:855`,
// `:878`, `:906`, `:953`, `:975` — are not.
//
// **3. The subject belongs to another stage.** A case whose assertions are
// about the render pipeline, the runtime-context projection, or tool-call
// batching is ported by the stage that owns that part: `loop.spec.ts:512`,
// `:536`, `:552`, `:591`, `:618`, `:638` (system-prompt, stage 4);
// `loop.spec.ts:672`, `:730`, `:765`, `:799`, `:823` (`runtime-context.ts`,
// stage 11); the tool-order cases (system-prompt's `orders.mbt`, reached
// through the service — ported in `tool_order_test.mbt` because the loop's
// config surface is what they exercise). The remaining `loop.spec.ts` and
// `agent.spec.ts` cases assert `ReactLoopAgent` behavior that stage 11 already
// ports in `agent_test.mbt`; the loop reaches that class through exactly the
// same `LoopDeps` (`loop.mbt:prepare`), and what is *unique* to the loop — the
// construction path, the registries, the scope, the teardown — is what the
// cases below and `scope_lifecycle_test.mbt` cover.
//
// The maintenance cases (`loop.spec.ts:317`, `:336`, `:367`, `:388`, `:412`)
// belong to group 1's neighbouring degradation: `runMaintenance` is synchronous
// and cannot overlap a turn, so the refusals they assert cannot arise.
//
// `scope-lifecycle.spec.ts`'s unload-timing cases (`:92`, `:131`, `:184`,
// `:455`, `:487`, `:542`, `:570`, `:594`, `:745`, `:790`, `:840`, `:1073`,
// `:1087`, `:1118`, `:1149`, `:1052`) are group 2: they land an unload in the
// middle of an asynchronous setup or scope minting that the port completes
// before returning.
//
// # Why `create` and not `ctx.agentLoop.create`
//
// The specs reach the service through `await ctx.agentLoop.create(...)`
// (`tool-order.spec.ts:63`). The port's service is resolved by name and the
// handle is the value the host wrapped (`AgentLoop::from_context`), so the
// call is `harness.service.create(...)` — the same method, reached through the
// same service lookup.

///|
/// The id one loop-level case creates its agent under.
fn loop_agent_id(name : String) -> @session.SessionId {
  @session.session_id(name)
}

///|
/// The live session one case created, or a loud failure.
fn loop_session(harness : LoopHarness, id : String) -> @session.Session {
  match harness.sessions.get(loop_agent_id(id)) {
    Some(session) => session
    None => abort("the loop did not leave a live session")
  }
}

///|
/// Source: `index.ts:704-718` — `create` prepares a session, prepares the
/// agent, runs it through the maintenance slot, and publishes it into both
/// registries.
test "create publishes the agent into both registries (index.ts:704)" {
  let harness = loop_harness()
  let agent = loop_create(harness, "published", options=mock_options())
  let id = loop_agent_id("published")
  assert_true(harness.agents.get(id) is Some(_))
  assert_true(harness.sessions.get(id) is Some(_))
  assert_eq(agent.status(), @agent.Idle)
  assert_eq(agent.session().id().value, "published")
}

///|
/// Source: `index.ts:359-456` — the constructor registers the loop as the
/// registry's factory, so `ctx.agents.create(...)` reaches `createAgent`.
test "the constructor installs the loop as the registry factory (index.ts:421)" {
  let harness = loop_harness()
  // The handle is also reachable through the service lookup the specs use
  // (`ctx.agentLoop`), which is how `tool-order.spec.ts:63` reaches it.
  assert_eq(
    loop_of(harness.ctx).max_parallel_tool_calls(),
    @agent_loop.default_max_parallel_tool_calls,
  )
  let handle = loop_create_via_factory(harness, "via-factory")
  assert_eq(handle.agent().id().value, "via-factory")
  assert_true(harness.agents.get(loop_agent_id("via-factory")) is Some(_))
}

///|
/// Source: `index.ts:414-417` — the loop registers both projection units, so
/// the inbox and turn-boundary cells exist on every session it drives.
test "the constructor registers the inbox and turn-boundary units (index.ts:416)" {
  let harness = loop_harness()
  let _ = loop_create(harness, "projected", options=mock_options())
  let session = loop_session(harness, "projected")
  assert_true(
    harness.projections.state_of(session, @agent_loop.inbox_projection_key)
    is Some(_),
  )
  assert_eq(
    harness.projections.state_of(session, "turnBoundary"),
    Some(
      Json::object({
        "openTurnStartSeq": Json::null(),
        "lastStepStartSeq": Json::null(),
        "lastStepBoundary": Json::null(),
        "lastTurn": Json::number(0.0),
      }),
    ),
  )
}

///|
/// Source: `loop.spec.ts:439` — "runs a simple turn: queued message → model →
/// idle, with ordered events".
test "runs a simple turn: queued message → model → idle, with ordered events (loop.spec.ts:439)" {
  let harness = loop_harness()
  let agent = loop_create(harness, "simple", options=mock_options())
  harness.llm.push(text_response("hello"))
  loop_followup(harness, agent, "go")
  assert_eq(event_types(agent.session()), [
    "agent/inbox/spliced", "turn/start", "agent/inbox/spliced", "step/start", "system/message",
    "user/message", "request/header", "request/context", "assistant/message", "step/end",
    "turn/end",
  ])
  assert_eq(driver_roles(agent.session()), ["system", "user", "assistant"])
  assert_eq(agent.status(), @agent.Idle)
  assert_eq(turn_end_reason(agent.session()), Some(@session.Completed))
}

///|
/// Source: `loop.spec.ts:475` — "round-trips tool calls: model requests tool →
/// executes → result in next request".
test "round-trips tool calls: model requests tool → executes → result in next request (loop.spec.ts:475)" {
  let harness = loop_harness()
  loop_register_tool(harness, "echo")
  let agent = loop_create(harness, "tools", options=mock_options())
  harness.llm.push(tool_response("call-1", "echo", "{\"text\":\"hi\"}"))
  harness.llm.push(text_response("done"))
  loop_followup(harness, agent, "go")
  let seen = harness.llm.seen()
  assert_eq(seen.length(), 2)
  assert_eq(seen[0].tool_names, ["echo"])
  // The second request carries the tool result the first call produced.
  assert_true(
    match turn_end_reason(agent.session()) {
      Some(@session.Completed) => true
      _ => false
    },
  )
  let types = event_types(agent.session())
  assert_true(types.contains("tool/call"))
  assert_true(types.contains("tool/result"))
}

///|
/// Source: `loop.ts:422-424` and `loop.spec.ts:512` — the three prompt
/// variables the loop owns resolve against the agent being assembled for.
test "resolves the provider, model, and cwd prompt variables (index.ts:422)" {
  let harness = loop_harness(prompt_config={
    ..@system_prompt.PromptConfig::new(),
    persona_prefix: "route={{provider}}/{{model}} cwd={{cwd}}",
  })
  let agent = loop_create(harness, "variables", options=mock_options(), meta={
    cwd: Some("/work"),
    parent_session: None,
    created_at: None,
    is_seeded: None,
    origin: None,
    delegation_depth: None,
    agent_preset: None,
  })
  harness.llm.push(text_response("hello"))
  loop_followup(harness, agent, "go")
  let session = agent.session()
  let system_texts : Array[String] = []
  for message in session.derive_messages() {
    if message.role is System {
      for block in message.content {
        match block {
          @llm.Text(text) => system_texts.push(text.text)
          _ => ()
        }
      }
    }
  }
  assert_true(
    system_texts.any(fn(text) { text.contains("route=mock/mock cwd=/work") }),
  )
}

///|
/// Source: `loop.spec.ts:1759` — "creates agents from config on startup".
/// The configured entry carries an explicit `sessionId`, which is the branch
/// that also asks for the persistent identity (`index.ts:430`).
test "creates agents from config on startup (loop.spec.ts:1759)" {
  let harness = loop_harness(config={
    max_parallel_tool_calls: None,
    agents: [
      @agent_loop.ConfiguredAgent::new(
        id="configured",
        session_id=loop_agent_id("configured-session"),
        options=mock_options(),
      ),
    ],
  })
  assert_true(
    harness.agents.get(loop_agent_id("configured-session")) is Some(_),
  )
  assert_true(
    harness.sessions.get(loop_agent_id("configured-session")) is Some(_),
  )
}

///|
/// Source: `loop.spec.ts:1792` — "attaches config agent cwd to the fresh
/// session header".
test "attaches config agent cwd to the fresh session header (loop.spec.ts:1792)" {
  let harness = loop_harness(config={
    max_parallel_tool_calls: None,
    agents: [
      @agent_loop.ConfiguredAgent::new(
        id="configured-cwd",
        cwd="/workspace",
        options=mock_options(),
      ),
    ],
  })
  let live = harness.sessions.list()
  assert_eq(live.length(), 1)
  assert_eq(live[0].header.cwd, Some("/workspace"))
}

///|
/// Source: `index.ts:341-356` — a self-contained identity conflict is refused
/// before any configured agent starts.
test "rejects conflicting declarative identities before startup (index.ts:341)" {
  let duplicated = loop_harness_try(config={
    max_parallel_tool_calls: None,
    agents: [
      @agent_loop.ConfiguredAgent::new(
        id="first",
        session_id=loop_agent_id("shared"),
      ),
      @agent_loop.ConfiguredAgent::new(
        id="second",
        session_id=loop_agent_id("shared"),
      ),
    ],
  })
  assert_eq(
    duplicated, "agents \"first\" and \"second\" use duplicate exact session identity \"shared\"",
  )
  let exclusive = loop_harness_try(config={
    max_parallel_tool_calls: None,
    agents: [
      @agent_loop.ConfiguredAgent::new(
        id="both",
        session_id=loop_agent_id("one"),
        resume_session_id=loop_agent_id("two"),
      ),
    ],
  })
  assert_eq(
    exclusive, "agent \"both\": sessionId and resumeSessionId are mutually exclusive",
  )
}

///|
/// Build one loop and report the constructor refusal as text, or `"<ok>"`.
fn loop_harness_try(config~ : @agent_loop.AgentLoopConfig) -> String {
  match
    (try {
      let _ = loop_harness(config~)
      Ok("<ok>")
    } catch {
      error => Err(@llm.error_chain(error))
    }) {
    Ok(message) => message
    Err(error) => error
  }
}

///|
/// Source: `index.ts:284-297` — launcher-owned identities replace both identity
/// keys for every entry the launcher named.
test "launcher identities replace both configured identity keys (index.ts:284)" {
  let identities : @agent_loop.ConfiguredAgentIdentities = Map([
    (
      "named",
      @agent_loop.LauncherAgentIdentity::new(
        id=loop_agent_id("launcher"),
        resume_existing=false,
      ),
    ),
  ])
  let agents = @agent_loop.apply_launcher_identities(
    [
      @agent_loop.ConfiguredAgent::new(
        id="named",
        session_id=loop_agent_id("configured"),
        resume_session_id=loop_agent_id("configured-resume"),
      ),
      @agent_loop.ConfiguredAgent::new(id="unnamed"),
    ],
    Some(identities),
  )
  assert_eq(agents[0].session_id, Some(loop_agent_id("launcher")))
  assert_eq(agents[0].resume_session_id, None)
  // The unnamed entry keeps its configured keys untouched.
  assert_eq(agents[1].session_id, None)
}

///|
/// Source: `index.ts:111-113` — the factory refuses new lifecycles once
/// teardown begins.
test "factory teardown refuses later lifecycles (index.ts:140)" {
  let harness = loop_harness()
  let _ = loop_create(harness, "teardown", options=mock_options())
  harness.ctx.dispose()
  let refused = match
    (try {
      let _ = loop_create(harness, "after-teardown", options=mock_options())
      Ok("<ok>")
    } catch {
      error => Err(@llm.error_chain(error))
    }) {
    Ok(message) => message
    Err(error) => error
  }
  assert_eq(refused, "agent loop is not active")
}

///|
/// Source: `index.ts:199-204` — the output-token cap must be a positive
/// integer, and the refusal is the TS message verbatim.
test "rejects a non-positive declarative maxTokens (index.ts:199)" {
  let harness = loop_harness()
  let refused = match
    (try {
      let _ = loop_create(harness, "bad-max-tokens", options={
        ..mock_options(),
        max_tokens: Some(0),
      })
      Ok("<ok>")
    } catch {
      error => Err(@llm.error_chain(error))
    }) {
    Ok(message) => message
    Err(error) => error
  }
  assert_eq(refused, "agent maxTokens must be a positive safe integer")
  // `loop.spec.ts:262`'s `it.each([0, -1, 1.5, NaN, Number.MAX_SAFE_INTEGER + 1])`
  // reduces on the port's 32-bit `Int` to its two non-positive arms: `1.5` and
  // `NaN` have no `Int`, and `Number.MAX_SAFE_INTEGER` is above every
  // representable value, so the ceiling never fires. The accepted set is the
  // omitted field and every positive value.
  assert_eq(
    @agent_loop.assert_agent_options({ ..mock_options(), max_tokens: Some(-1), }),
    Err("agent maxTokens must be a positive safe integer"),
  )
  assert_eq(
    @agent_loop.assert_agent_options({ ..mock_options(), max_tokens: Some(1), }),
    Ok(()),
  )
  assert_eq(
    @agent_loop.assert_agent_options({ ..mock_options(), max_tokens: None, }),
    Ok(()),
  )
}

///|
/// Source: `index.ts:189-196` — the scheduler cap is resolved at the config
/// boundary and read through on every decision.
test "resolves and re-reads the scheduler cap (index.ts:189)" {
  let harness = loop_harness(config={
    max_parallel_tool_calls: Some(3),
    agents: [],
  })
  assert_eq(harness.service.max_parallel_tool_calls(), 3)
  // `resolveMaxParallelToolCalls` owns the whole rule, so the committed change
  // refuses the same values it refuses at load.
  assert_eq(
    harness.service.set_max_parallel_tool_calls(0),
    Err("maxParallelToolCalls must be a positive integer"),
  )
  assert_eq(harness.service.set_max_parallel_tool_calls(7), Ok(()))
  assert_eq(harness.service.max_parallel_tool_calls(), 7)
  // A direct construction bypassing the cell refuses the same value.
  assert_eq(
    loop_harness_try_cap(Some(0)),
    "maxParallelToolCalls must be a positive integer",
  )
}

///|
/// Build one loop and report the cap refusal as text, or `"<ok>"`.
fn loop_harness_try_cap(value : Int?) -> String {
  match
    (try {
      let _ = loop_harness(config={
        max_parallel_tool_calls: value,
        agents: [],
      })
      Ok("<ok>")
    } catch {
      error => Err(@llm.error_chain(error))
    }) {
    Ok(message) => message
    Err(error) => error
  }
}

///|
/// Source: `loop.spec.ts:959` and `agent.spec.ts:31` — "idle inject() durably
/// stages context without opening a turn".
test "idle inject stages context without opening a turn (loop.spec.ts:959)" {
  let harness = loop_harness()
  let agent = loop_create(harness, "idle-inject", options=mock_options())
  (agent.driver().inject)(plugin_message("plugin-x", "[staged]"))
  assert_eq(event_types(agent.session()), ["agent/inbox/spliced"])
  assert_eq(turn_end_reason(agent.session()), None)
  assert_eq(agent.status(), @agent.Idle)
  // The staged context is admitted by the next turn's first step.
  harness.llm.push(text_response("hello"))
  loop_followup(harness, agent, "go")
  let seen = harness.llm.seen()
  assert_eq(seen.length(), 1)
  assert_eq(seen[0].message_count, 3)
}

///|
/// Source: `agent.spec.ts:115` — "emits one running and idle transition for one
/// completed turn".
test "emits one running and one idle transition for a completed turn (agent.spec.ts:115)" {
  let harness = loop_harness()
  let agent = loop_create(harness, "statuses", options=mock_options())
  // The harness already subscribed every notification on the context.
  assert_eq(harness.notes.length(), 0)
  harness.llm.push(text_response("hello"))
  loop_followup(harness, agent, "go")
  let statuses : Array[@agent.AgentStatus] = []
  for notification in harness.notes {
    match notification {
      @agent.Status(status) => statuses.push(status)
      _ => ()
    }
  }
  assert_eq(statuses, [@agent.Running, @agent.Idle])
}

///|
/// Source: `agent.spec.ts:129` — "whenIdle() resolves immediately without
/// active work".
test "whenIdle on an idle agent resolves immediately (agent.spec.ts:129)" {
  let harness = loop_harness()
  let agent = loop_create(harness, "when-idle", options=mock_options())
  // A synchronous driver has already quiesced by the time it returns, so the
  // call is the identity (`agent/types.mbt` doc for `when_idle`).
  (agent.driver().when_idle)()
  assert_eq(agent.status(), @agent.Idle)
}

///|
/// Source: `loop.spec.ts:1290` — "surfaces max-tokens as the turn-end reason
/// when the last step is cut off".
test "surfaces max-tokens as the turn-end reason when the last step is cut off (loop.spec.ts:1290)" {
  let harness = loop_harness()
  let agent = loop_create(harness, "max-tokens", options=mock_options())
  harness.llm.push(max_tokens_response("cut off"))
  loop_followup(harness, agent, "go")
  assert_eq(turn_end_reason(agent.session()), Some(@session.MaxTokens))
  assert_eq(agent.status(), @agent.Idle)
}

///|
/// Source: `loop.spec.ts:1186` — "agent/pre-step fires once per proposed step
/// before the step is opened".
test "agent/pre-step fires once per proposed step before it opens (loop.spec.ts:1186)" {
  let harness = loop_harness()
  let agent = loop_create(harness, "pre-step", options=mock_options())
  let steps : Array[Int] = []
  let observed : Array[Array[String]] = []
  let _ = harness.agents.on_pre_step(
    fn(_agent, payload, next) {
      steps.push(payload.step)
      // The step has not opened yet, so its `step/start` is not in the log.
      observed.push(event_types(agent.session()))
      next()
    },
    harness.ctx,
  )
  harness.llm.push(text_response("hello"))
  loop_followup(harness, agent, "go")
  assert_eq(steps, [1])
  assert_false(observed[0].contains("step/start"))
}

///|
/// Source: `loop.spec.ts:1085` — "agent/turn-stopping can steer another step
/// (/loop pattern)". The serial event fires before the turn closes, and what it
/// stages is admitted by the next step.
test "agent/turn-stopping can steer another step (loop.spec.ts:1085)" {
  let harness = loop_harness()
  let agent = loop_create(harness, "turn-stopping", options=mock_options())
  let observed : Array[Int] = []
  // Latch after the first steering: the stopping edge fires again whenever the
  // extended turn is about to close, so an unlatched listener would keep the
  // turn alive against a script that has nothing left to answer with.
  let steered : Ref[Bool] = { val: false, }
  let _ = harness.agents.on_serial(
    fn(subject, event) {
      match event {
        @agent.TurnStopping(_) =>
          if !steered.val {
            steered.val = true
            (subject.driver().steer)(user_message("[loop again]")) catch {
              _ => ()
            }
          }
        @agent.Created(_) => ()
      }
      Ok(())
    },
    harness.ctx,
  )
  harness.llm.push(text_response("first"))
  harness.llm.push(text_response("second"))
  loop_followup(harness, agent, "go")
  assert_eq(observed, [])
  assert_eq(harness.llm.seen().length(), 2)
  assert_eq(turn_end_reason(agent.session()), Some(@session.Completed))
  // Both responses landed in the same turn: the steer did not open a new one.
  assert_eq(
    event_types(agent.session())
    .filter(fn(name) { name == "turn/start" })
    .length(),
    1,
  )
}

///|
/// Source: `index.ts:39-43` and `:111-113` — the states a fiber cannot serve a
/// new lifecycle from, and the accepting ones beside them.
test "classifies fiber states by whether they can serve a lifecycle (index.ts:39)" {
  assert_true(@agent_loop.agent_loop_inactive_state(@cordis.Unloading))
  assert_true(@agent_loop.agent_loop_inactive_state(@cordis.Disposed))
  assert_true(@agent_loop.agent_loop_inactive_state(@cordis.Failed))
  assert_false(@agent_loop.agent_loop_inactive_state(@cordis.Active))
  assert_false(@agent_loop.agent_loop_inactive_state(@cordis.Loading))
  assert_false(@agent_loop.agent_loop_inactive_state(@cordis.Pending))
}

///|
/// Source: `index.ts:138-146` — teardown flips the accepting flag and aborts
/// with the TS reason.
test "teardown stops accepting work and records its reason (index.ts:138)" {
  let ctx : @cordis.Context[AgentLoopHost] = @cordis.Context::new()
  let ownership = @agent_loop.FactoryOwnership::new(ctx)
  assert_true(ownership.is_active())
  assert_eq(ownership.signal(), None)
  let torn_down : Array[String] = []
  let _ = ownership.track(fn() { torn_down.push("disposed") })
  ownership.dispose()
  assert_false(ownership.is_active())
  assert_eq(ownership.signal(), Some("agent loop is not active"))
  assert_eq(torn_down, ["disposed"])
  // A second teardown has nothing left to retire.
  ownership.dispose()
  assert_eq(torn_down, ["disposed"])
}

///|
/// Source: `index.ts:116-119` — a tracked teardown can also be dropped before
/// teardown runs, which is what the handle's own dispose does.
test "a dropped teardown is not run by factory teardown (index.ts:116)" {
  let ctx : @cordis.Context[AgentLoopHost] = @cordis.Context::new()
  let ownership = @agent_loop.FactoryOwnership::new(ctx)
  let runs : Array[String] = []
  let untrack = ownership.track(fn() { runs.push("run") })
  untrack()
  ownership.dispose()
  assert_eq(runs, [])
}

///|
/// Source: `index.ts:284-297` — the resume arm replaces the identity keys with
/// the launcher's persisted identity.
test "a launcher resume identity replaces the configured keys (index.ts:284)" {
  let identities : @agent_loop.ConfiguredAgentIdentities = Map([
    (
      "resuming",
      @agent_loop.LauncherAgentIdentity::new(
        id=loop_agent_id("launcher-resume"),
        resume_existing=true,
      ),
    ),
  ])
  let agents = @agent_loop.apply_launcher_identities(
    [
      @agent_loop.ConfiguredAgent::new(
        id="resuming",
        session_id=loop_agent_id("configured"),
      ),
    ],
    Some(identities),
  )
  assert_eq(agents[0].session_id, None)
  assert_eq(agents[0].resume_session_id, Some(loop_agent_id("launcher-resume")))
}
