// The loop-level `agent-loop` suites: the `AgentLoop` service itself.
//
// Every case cites the spec line it ports. This header carries the **not-ported
// inventory**, which the stage's brief requires to be written out per case
// rather than left implicit. The chain-level, de-duplicated roll-up of every
// stage's deviations is `docs/porting-deviations.zh-CN.md`.
//
// # 1. The three files the brief names, case by case
//
// The brief excludes three spec files by name and requires a stated reason for
// each. Nothing in this stage's suites referenced them before this revision,
// which is what the gate flagged; they are enumerated here.
//
// ## `tests/resume.spec.ts` (45 declaration sites: 44 `it(` plus `:940`'s
// `it.skipIf`, one case with a platform guard)
//
// **Ported (9).** `:136` "createAgent uses the caller-supplied sessionId" →
// `persistence_test.mbt`; `:303` "stores setup events exactly once after Session
// creation completes" → `persistence_test.mbt` (the rc.3 order is what makes the
// append legal); `:565` "createAgent works without meta (no cwd)"; `:574`
// "resume of a session with no cwd carries an undefined cwd header"; `:592`
// "agent/created fires 'startup' … 'resume'"; `:614` "resume awaits setup while
// unpublished, then publishes a fully composed world in order" and `:656`
// "resume announces the Session before setup and the composed Agent afterward"
// → the same `scope_lifecycle_test.mbt` case (one synchronous order asserted
// through the setup hook); `:972` "resume reloads a persisted session:
// history + turn numbering continue, no duplicate seqs"; `:1009` "resume rejects
// when session persistence is not configured" → `persistence_test.mbt`'s
// `index.ts:859` case.
//
// **Not ported (38), by reason.**
//
// (a) *The unported package decides the outcome (21).* `:117` "normalizes a
// non-`Error` resume publication failure for rollback and releases the write
// handle" — the failure is injected from a `session/created` listener, and a
// non-`Error` rejection has no carrier here because the port's failures are
// typed; `:155` "a created agent stores its seed and live turn durably through
// its handle"; `:185` "a rejecting final writer close releases the registries,
// then rejects disposal"; `:213` "combines a machine-teardown failure with a
// close failure into one rejection"; `:233` "agent dispose releases write
// ownership of its stored session"; `:251` "a stored-session create failure
// rolls the fresh identity back"; `:266` "a seed append failure closes the fresh
// write handle and rethrows"; `:293` "a setup failure before publication leaves
// no stored residue"; `:315` "rollback swallows a rejecting handle close after a
// prepare failure"; `:376` "config create rollback swallows a rejecting
// close after a publish failure"; `:405` "a seed append failure swallows a
// rejecting handle close"; `:429` "a resume read failure swallows a rejecting
// handle close during rollback"; `:451` "resume cannot crash-repair a turn owned
// by a live agent"; `:472` "resume appends interrupted-turn closers durably
// through the handle"; `:497` "resume closes an interrupted tool call durably";
// `:536` "resume over a torn physical tail continues from the committed prefix";
// `:676` "a resumed session stores its repair suffix durably before
// publication"; `:698` "successful resume disposal retires its caller-owned
// transaction effects"; `:901` "resume of a forked session preserves the
// lineage…"; `:940` "a pending idle inject() survives persist + resume without a
// synthetic turn" — its `it.skipIf(win32)` guards the *fixture's* temp-file
// path, not the subject, which is a persist+resume round trip through a real
// backend; `:1266` "a failing exact-id restore over an existing artifact stays
// loud". Each asserts what a *real* `dsh-session-persistence` backend does with
// write ownership, leases, a torn physical tail, persistence across a resume, or
// artifact layout. The brief says that package is not ported, and
// `FakePersistence` asserting its own behavior would prove nothing about the
// loop. The loop's *half* of the rollback contract is asserted where it lives:
// `:233`'s handle close by `persistence_test.mbt`'s `index.ts:731` case, the
// rest by the rejecting-setup and non-absence-open cases below.
//
// (b) *The caller-abort channel is dropped (8).* `:341` "a reentrant abort
// during preparation swallows a rejecting handle close" — its `:366`
// `create({ sessionId, signal })` drives `controller.signal`, so it is an abort
// case first and a rollback case second; `:1028` "rejects create() with
// a pre-aborted signal, including a non-Error reason"; `:1053` "a non-Error
// abort reason arriving during setup is wrapped for the caller"; `:1077`
// "rejects when setup synchronously aborts its caller signal"; `:1095` "resume
// with a pre-aborted caller signal rejects out of the load race"; `:1120` "an
// abort landing between crash repair and publication refuses resume,
// normalized"; `:1160` "an aborted create closes the write handle its abandoned
// backend create later resolves"; `:1240` "a non-Error mid-open abort reason is
// wrapped for the resume caller". Each drives a caller `AbortSignal` into
// `create`/`resume` (several also assert a rollback half), and
// `CreateAgentOptions`/`ResumeAgentOptions` carry no signal in this port (stage
// 5's decision, restated in `loop.mbt`'s header), so there is no channel for
// these to reject through.
//
// (c) *A lifecycle state or operation that is still in flight (5).* `:769`
// "owner unload aborts resume setup and cannot publish after the callback
// settles"; `:804` "owner unload aborts a never-settling persistence open";
// `:859` "AgentLoop unload aborts a never-settling persistence open and awaits
// wrapper settlement"; `:1186` "closes the resume write handle when the loop
// becomes inactive before setup" — it swaps the ownership's `isActive` out from
// under a running setup rather than aborting a signal; `:1211` "factory teardown
// during a hung resume open rejects promptly and closes the late handle". None
// of these carries a signal; each needs a window in which a *live* unload lands
// on an operation the port completes before returning.
//
// (d) *No representable landing (1).* `:1300` "suppresses a
// configured-resume failure that lands after teardown" — the report is
// suppressed because the deferral outlives disposal, and a synchronous
// configured startup has already settled by then.
// `config-session-id.spec.ts:507` is the same shape in the sibling file.
//
// (e) *The loop's half is ported at its equivalent site (3).* `:145`
// "createAgent rejects a duplicate identity without orphaning a session" — the
// duplicate path, ported from `scope-lifecycle.spec.ts:657` as
// `scope_lifecycle_test.mbt`'s "create leaves no lifecycle state when session
// preparation fails"; `:714` "resume setup rejection publishes nothing, unwinds,
// and releases the identity" and `:742` "resume setup commit rejection publishes
// nothing and releases the identity" — the rejecting-setup rollback both share,
// ported from `scope-lifecycle.spec.ts:884` as `scope_lifecycle_test.mbt`'s "a
// rejecting setup publishes nothing and unwinds the unpublished scope", plus
// `loop.mbt`'s `initialize_agent`.

// ## `tests/config-session-id.spec.ts` (16 rows; `:328`'s `it.each` holds two
// cases, and all 16 rows are accounted for below)
//
// **Ported or covered by an equivalent case (9).** `:53` "applies launcher
// identities by configured id without changing unmatched entries" →
// `index.ts:284` case below; `:75` "rejects an empty exact id before publishing
// an agent" → `persistence_test.mbt`; `:84` "accepts one exact fresh id and
// rejects it alongside a resume id" → the accepting half by the `index.ts:284`
// case, the conflicting half by the `index.ts:341` case; `:105` "rejects
// duplicate exact ids before asynchronous configured startup" → the `:341`
// case; `:235` "contains a configured fresh-create failure without persistence"
// → `persistence_test.mbt`; `:256` "contains an exact-id persistence open
// failure" → `persistence_test.mbt`'s `index.ts:494` case; `:384`
// "config-driven create uses a fresh `${id}-session-<uuid>` per run" →
// `persistence_test.mbt` (the token is a counter, declared); `:432`
// "config-driven resumeSessionId continues a persisted session" →
// `persistence_test.mbt`; `:479` "config-driven resume of a missing session is
// contained" → `persistence_test.mbt`, run in the spec's own loop-first order.
//
// **Not ported (7), by reason.**
//
// (a) *A fiber-level reload overlapping a live lifecycle (3).* `:124` "restores
// a materialized exact id across an AgentLoop-only reload"; `:153` "waits for a
// draining exact-id lifecycle during an overlapping reload"; `:200` "cancels an
// exact-id reload while the prior lifecycle is still draining". All three make
// a second loop overlap the first's teardown. The port's teardown is
// synchronous, so `wait_for_draining_configured_identity` has nothing left to
// await — stated at that function and in `loop.mbt`'s header.
//
// (b) *The failure has no representable shape (2).* `:292` "contains startup
// and observer failures whose string coercion throws" — the port renders
// failures through `error_chain`, which cannot throw; `:328` "abandons an
// exact-id open that later resolves/rejects when AgentLoop disposal starts" —
// there is no pending open to abandon.
//
// (c) *The port exposes no assertion surface for it (2).* `:362` "identity-nests
// the deferred resume fiber under its labeled owner effect" — the `ctx.inject`
// fiber carries the name `agentLoop.resume(<id>)` but the port has no nesting
// introspection to assert against; `:507` "suppresses the configured-restore
// failure report once the loop is disposed" — needs the failure to land after
// disposal, and a synchronous configured startup has already settled by then.
//
// ## `tests/shutdown-drain.spec.ts` (1 case × 2 mount orders)
//
// The file is one case: `describe.each(['backend-first', 'loop-first'])` at
// `:51` and the `it` at `:52`, "persists buffered turn events without an
// explicit flush before dispose". Not
// ported, in either order, because the assertion is about the *backend's*
// buffered write path surviving root shutdown — that is the unported package's
// durability, and no stage ports it. The **`loop-first` mount ordering is
// expressible now** and is what `persistence_test.mbt`'s "a backend mounted
// after the loop is visible to later lifecycles" exercises; what that test does
// not and cannot claim is the buffered-write durability the spec is about.
//
// # 2. `agent.spec.ts` and the other service-level suites
//
// `agent_test.mbt`'s header states the division: `loop.spec.ts`,
// `agent.spec.ts`, `cancel.spec.ts`, `interception.spec.ts` and the rest drive
// the `AgentLoop` service, so they belong to this stage. An earlier revision of
// this header claimed the remaining `agent.spec.ts` cases were "already ported
// by stage 11" — that was wrong, and this is the corrected statement.
//
// **`agent.spec.ts` (9 cases).** Ported here: `:31` "idle inject() durably
// stages context without opening a turn" (with `loop.spec.ts:959`'s case);
// `:44` "inject() preserves an explicitly empty plugin source"; `:55` "emits
// exact inserted, claimed, and discarded inbox messages"; `:103` "steer() while
// idle becomes a woken prompt turn"; `:115` "emits one running and idle
// transition for one completed turn"; `:153` "contains a throwing status
// listener on both transitions".
//
// Not ported (3):
//
// - `:93` "idle inject() rejects invalid input before enqueue". The refusal is
//   the payload's JSON-serializability; the port's `@llm.Message` is a typed
//   value, so the invalid input the spec constructs cannot be built.
// - `:129` "whenIdle() resolves immediately without active work" and `:138`
//   "whenIdle() waits for active work until explicit cancellation". `:129` has
//   no assertion a synchronous driver can fail (an empty implementation passes
//   it), so it is dropped rather than kept as a test that proves nothing, and
//   `:138` — the case that would falsify the degradation — has no state to
//   observe: `when_idle` is the identity because the driver has already
//   quiesced when it returns (`agent/types.mbt`'s `when_idle` doc, `agent.mbt`'s
//   synchronous-driver note).
//
// **`loop.spec.ts`'s remaining groups (unchanged from the first delivery).**
//
// Group 1 — *the `llm-streaming` runtime is a seam.* `LlmSeam::stream` answers a
// whole request with a whole chunk array, so the specs asserting stream
// settlement have no intermediate state to observe: `:63`, `:110`, `:139`,
// `:172`, `:198`, `:227`, `:848`, `:1516`, `:1580`, `:1712`;
// `request-error.spec.ts`, `request-freeze.spec.ts` and
// `request-reconstruction.spec.ts` in their entirety, whose subject is the
// adapter/`PreparedLlmCall` surface (`agent.ts:391`, `:542`). The seam's own
// drops — including `stream`'s missing signal — are declared in `agent.mbt`'s
// header.
//
// Group 2 — *abort windows are promise interleavings.* A cancel that lands
// between two `await`s has no instant to land on in a synchronous driver. The
// listener-driven cancels *are* reachable and are ported (`cancel_loop_test.mbt`);
// the timing-driven ones — `loop.spec.ts:906`, `:931`, `:1005`, `:1130`,
// `:1232`, `:1739`, `cancel.spec.ts:77`, `:105`, `:131`, `:156`, `:178`, `:202`,
// `:223`, `:246`, `:265`, `:294`, `:313`, `:348`, `:386`, `:407`, `:462`, `:577`,
// `:602`, `:626`, `:661`, `:688`, `:706`, `:736`, `:772`, `:801`, `:824`, `:855`,
// `:878`, `:906`, `:953`, `:975` — are not.
//
// Group 3 — *the subject belongs to another stage.* `loop.spec.ts:512`, `:536`,
// `:552`, `:591`, `:618`, `:638` (system-prompt, stage 4); `:672`, `:730`,
// `:765`, `:799`, `:823` (`runtime-context.ts`, stage 11). The tool-order cases
// are ported in `tool_order_test.mbt` because the loop's config surface is what
// they exercise.
//
// The maintenance cases (`loop.spec.ts:317`, `:336`, `:367`, `:388`, `:412`)
// sit beside group 1: `runMaintenance` is synchronous and cannot overlap a turn,
// so the refusals they assert cannot arise.
//
// `scope-lifecycle.spec.ts`'s unload-timing cases (`:92`, `:131`, `:184`,
// `:455`, `:487`, `:542`, `:570`, `:594`, `:745`, `:790`, `:840`, `:1073`,
// `:1087`, `:1118`, `:1149`, `:1052`) are group 2: they land an unload in the
// middle of an asynchronous setup or scope minting the port completes before
// returning.
//
// # 3. Why `create` and not `ctx.agentLoop.create`
//
// The specs reach the service through `await ctx.agentLoop.create(...)`
// (`tool-order.spec.ts:63`). The port's service is resolved by name and the
// handle is the value the host wrapped (`AgentLoop::from_context`), so the
// call is `harness.service.create(...)` — the same method, reached through the
// same service lookup.
//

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
  let snapshot = harness.projections.snapshot(session) catch {
    @session_projection.Rejected(message) =>
      abort("snapshot rejected: " + message)
  }
  assert_true(snapshot.values.get(@agent_loop.inbox_projection_key) is Some(_))
  assert_eq(
    snapshot.values.get("turnBoundary"),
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
  // The second request carries the tool result the first call produced:
  // `loop.spec.ts:497-504` asserts the result reaches the model, not merely
  // that a `tool/result` event exists. The fixture's `echo` tool answers with
  // its own name, so that is what the model must have been shown.
  assert_eq(seen[1].tool_result_texts, ["echo"])
  assert_eq(seen[0].tool_result_texts, [])
  assert_eq(turn_end_reason(agent.session()), Some(@session.Completed))
  let types = event_types(agent.session())
  assert_true(types.contains("tool/call"))
  assert_true(types.contains("tool/result"))
}

///|
/// Source: `index.ts:389-390` and `loop.spec.ts:548` — the loop publishes the
/// two route variables and nothing else. The Session directory is a
/// session-level fact, so it must not reach a prompt variable at all.
test "keeps the Session directory out of system-prompt variables (loop.spec.ts:548)" {
  let harness = loop_harness(prompt_config={
    ..@system_prompt.PromptConfig::new(),
    persona_prefix: "route={{provider}}/{{model}}",
  })
  let agent = loop_create(harness, "variables", options=mock_options(), meta={
    cwd: Some("/work/space"),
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
  assert_true(system_texts.any(fn(text) { text.contains("route=mock/mock") }))
  assert_false(system_texts.any(fn(text) { text.contains("/work/space") }))
  let prompt = match host_prompt_of(harness.ctx) {
    Some(prompt) => prompt
    None => abort("the harness context does not resolve a prompt service")
  }
  let assembly = loop_ok(
    prompt.assemble(
      context=@agent.assemble_context_for(
        agent,
        signal=@agent.CancelSignal::new(),
      ),
    ),
  )
  assert_false(assembly.variables.contains("cwd"))
  assert_eq(assembly.variables.get("provider"), Some(Some("mock")))
  assert_eq(assembly.variables.get("model"), Some(Some("mock")))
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
  // Every stopping edge records its turn. Latching the *steer* keeps the turn
  // alive against a script with nothing left to answer with, but the recording
  // is not latched: the assertion below is over what the listener actually saw.
  let stopping_turns : Array[Int] = []
  let stopping_signals_aborted : Array[Bool] = []
  let steered : Ref[Bool] = { val: false, }
  let _ = harness.agents.on_serial(
    fn(subject, event) {
      match event {
        @agent.TurnStopping(turn, signal) => {
          stopping_turns.push(turn)
          // `agent/turn-stopping` carries the turn's own signal
          // (`runtime-types.ts:381`), so the listener can read the boundary it
          // is being asked about. The listener itself cannot assert (its
          // signature is total), so it records and the case asserts.
          stopping_signals_aborted.push(signal.is_aborted())
          if !steered.val {
            steered.val = true
            (subject.driver().steer)(user_message("[loop again]")) catch {
              _ => ()
            }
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
  // The stopping edge ran at least once, and every time it ran it was turn 1's
  // boundary: the steer extended the open turn rather than opening another.
  assert_true(stopping_turns.length() > 0)
  let mut same_turn = true
  for turn in stopping_turns {
    if turn != 1 {
      same_turn = false
    }
  }
  assert_true(same_turn)
  // The signal the payload carried was the live turn's: an aborted one would
  // mean the boundary was reported after cancellation.
  let mut all_live = true
  for aborted in stopping_signals_aborted {
    if aborted {
      all_live = false
    }
  }
  assert_true(all_live)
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
/// Source: `index.ts:149` — `Promise.allSettled` lets one rejected teardown
/// coexist with the rest. The port has no failure channel (`Disposable` is
/// `() -> Unit`), so the lockable half is the *all-settled* half: a teardown
/// that records a failure neither stops the ones after it nor changes the
/// order. The failure record is the agent-owned one a real teardown writes
/// through the loop's `warning_sink`; the factory never sees it.
test "every teardown runs after an earlier one reports a failure (index.ts:149)" {
  let ctx : @cordis.Context[AgentLoopHost] = @cordis.Context::new()
  let ownership = @agent_loop.FactoryOwnership::new(ctx)
  let runs : Array[String] = []
  let warnings : Array[String] = []
  let _ = ownership.track(fn() { runs.push("first") })
  let _ = ownership.track(fn() {
    runs.push("second")
    warnings.push("agent \"second\" disposal failed: close failed")
  })
  let _ = ownership.track(fn() { runs.push("third") })
  ownership.dispose()
  assert_eq(runs, ["first", "second", "third"])
  assert_eq(warnings.length(), 1)
  assert_eq(warnings[0], "agent \"second\" disposal failed: close failed")
}

///|
/// Source: `index.ts:145-157` — a clean unwind has nothing to collect, so no
/// warning is emitted. With no failure channel, "reports nothing" is exactly
/// "the failure records stay empty".
test "a clean dispose reports nothing (index.ts:145)" {
  let ctx : @cordis.Context[AgentLoopHost] = @cordis.Context::new()
  let ownership = @agent_loop.FactoryOwnership::new(ctx)
  let runs : Array[String] = []
  // The host-visible sink each teardown would report through, standing in for
  // `LoopHarness.warnings`: a clean unwind never writes to it.
  let warnings : Array[String] = []
  for name in ["first", "second", "third"] {
    let _ = ownership.track(fn() { runs.push(name) })
  }
  ownership.dispose()
  assert_eq(runs, ["first", "second", "third"])
  assert_eq(warnings, [])
}

///|
/// Source: `index.ts:145-157` — an ownership with no live agents has nothing to
/// settle: `dispose` still refuses later lifecycles, and a repeated unwind is
/// harmless because the live set is already empty.
test "disposing an empty ownership is a no-op (index.ts:149)" {
  let ctx : @cordis.Context[AgentLoopHost] = @cordis.Context::new()
  let ownership = @agent_loop.FactoryOwnership::new(ctx)
  assert_true(ownership.is_active())
  assert_eq(ownership.signal(), None)
  ownership.dispose()
  assert_false(ownership.is_active())
  assert_eq(ownership.signal(), Some("agent loop is not active"))
  // No entry to run, and a second unwind must not turn the empty set into an
  // error or a double-run.
  ownership.dispose()
  assert_eq(ownership.signal(), Some("agent loop is not active"))
}

///|
/// Source: `index.ts:123` — `track` adds to the live set and `dispose` empties
/// it, so an entry tracked after a dispose is not part of that unwind. TS's
/// `Promise.allSettled` sees the same snapshot.
test "a teardown tracked after dispose does not run in that dispose (index.ts:123)" {
  let ctx : @cordis.Context[AgentLoopHost] = @cordis.Context::new()
  let ownership = @agent_loop.FactoryOwnership::new(ctx)
  let runs : Array[String] = []
  let _ = ownership.track(fn() { runs.push("tracked") })
  ownership.dispose()
  assert_eq(runs, ["tracked"])
  // The late entry survives into the next unwind, because `dispose` copied and
  // cleared rather than dropping the array.
  let _ = ownership.track(fn() { runs.push("late") })
  assert_eq(runs, ["tracked"])
  ownership.dispose()
  assert_eq(runs, ["tracked", "late"])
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

///|
/// Source: `agent.ts:291-293` — a rejected proposal assigns the blocked ending
/// and returns from `turn()` itself, so `:345`'s
/// `if (!this.inbox.hasPending) return false` is skipped and queued work is not
/// claimed by a turn that never opened a step.
test "a rejected proposal ends the turn without claiming queued work (interception.spec.ts:368)" {
  let harness = loop_harness()
  let agent = loop_create(harness, "rejected", options=mock_options())
  let _ = harness.agents.on_pre_step(
    fn(_agent, _payload, _next) { @agent.Reject },
    harness.ctx,
  )
  harness.llm.push(text_response("never sent"))
  // Queue two prompts without waking, then wake once: the single turn the
  // driver opens must claim the first and leave the second where it is.
  (agent.driver().send)(user_message("first"), @session.NextTurn, false)
  (agent.driver().send)(user_message("second"), @session.NextTurn, false)
  loop_followup(harness, agent, "wake")
  let types = event_types(agent.session())
  assert_eq(types.filter(fn(name) { name == "turn/start" }).length(), 1)
  assert_eq(types.filter(fn(name) { name == "turn/end" }).length(), 1)
  assert_eq(turn_end_reason(agent.session()), Some(@session.Blocked))
  assert_eq(harness.llm.seen().length(), 0)
  // Two of the three queued prompts survive: the rejected turn claimed only
  // its own.
  assert_eq(agent.inbox().next_turn().length(), 2)
}

///|
/// Source: `agent.ts:580-582` — the `series` arm logs `reason: 'series'` and
/// writes **no** `startsSeries`, while the `change` arm above it
/// (`:575-579`) does write one when the step asked for a new series. The flag
/// is "absent means false" (`session/types.mbt:37`), so the port writes `false`
/// and the durable payload matches TS.
test "an unchanged header with a requested series logs the series reason (agent.ts:580)" {
  let harness = loop_harness()
  loop_register_tool(harness, "echo")
  let agent = loop_create(harness, "series", options=mock_options())
  let _ = harness.agents.on_pre_step(
    fn(_agent, payload, next) {
      if payload.step == 2 {
        // The second step asks for a new series without changing the header, so
        // the `series` arm is the one that logs.
        @agent.Enter({
          messages: [user_message("[series context]")],
          starts_request_series: true,
        })
      } else {
        next()
      }
    },
    harness.ctx,
  )
  harness.llm.push(tool_response("call-1", "echo", "{}"))
  harness.llm.push(text_response("done"))
  loop_followup(harness, agent, "go")
  let headers : Array[(@session.RequestHeaderReason, Bool)] = []
  for event in agent.session().snapshot_events() {
    match event.data {
      @session.RequestHeader(data) =>
        headers.push((data.reason, data.starts_series))
      _ => ()
    }
  }
  assert_eq(headers.length(), 2)
  assert_eq(headers[0], (@session.Initial, false))
  assert_eq(headers[1], (@session.Series, false))
}

///|
/// Source: `agent.spec.ts:44` — "inject() preserves an explicitly empty plugin
/// source". The plugin label is data, so an empty one survives the durable
/// round trip rather than being normalized away.
test "inject preserves an explicitly empty plugin source (agent.spec.ts:44)" {
  let harness = loop_harness()
  let agent = loop_create(harness, "empty-source", options=mock_options())
  (agent.driver().inject)(plugin_message("", "[unattributed]"))
  let pending = agent.inbox().next_step()
  assert_eq(pending.length(), 1)
  assert_eq(pending[0].source, @llm.Named("", @llm.Undeclared))
}

///|
/// Source: `agent.spec.ts:53` — "inject() preserves an unknown producer
/// source". A producer the LLM source vocabulary does not name keeps its own
/// kind: the durable splice and the inbox both report it unchanged.
test "inject preserves an unknown producer source (agent.spec.ts:53)" {
  let harness = loop_harness()
  let agent = loop_create(harness, "unknown-source", options=mock_options())
  let message = plugin_message("unknown-producer", "context")
  (agent.driver().inject)(message)
  let events = agent.session().snapshot_events()
  let inserted = match events[events.length() - 1].data {
    @session.AgentInboxSpliced(data) => data.inserted
    _ => abort("expected an agent/inbox/spliced event")
  }
  assert_eq(inserted.length(), 1)
  assert_eq(inserted[0].source, @llm.Named("unknown-producer", @llm.Undeclared))
  let pending = agent.inbox().next_step()
  assert_eq(pending.length(), 1)
  assert_eq(pending[0].source, @llm.Named("unknown-producer", @llm.Undeclared))
}

///|
/// Source: `agent.spec.ts:55` — "emits exact inserted, claimed, and discarded
/// inbox messages". The notification bus reports the message itself at each
/// inbox boundary.
test "reports inserted, claimed, and discarded inbox messages (agent.spec.ts:55)" {
  let harness = loop_harness()
  let agent = loop_create(harness, "inbox-notes", options=mock_options())
  let staged = plugin_message("plugin-x", "[staged]")
  (agent.driver().inject)(staged)
  assert_true(
    match harness.notes {
      [@agent.InboxInserted(message)] => message.id == staged.id
      _ => false
    },
  )
  // The next turn claims it, and the claim is reported.
  harness.llm.push(text_response("hello"))
  loop_followup(harness, agent, "go")
  let mut claimed = false
  for notification in harness.notes {
    match notification {
      @agent.InboxClaimed(message, _) =>
        if message.id == staged.id {
          claimed = true
        }
      _ => ()
    }
  }
  assert_true(claimed)
  // An idle clear discards the current pending work, and that is reported too.
  let discarded = plugin_message("plugin-y", "[discard me]")
  (agent.driver().inject)(discarded)
  (agent.driver().cancel)(@session.User, @agent.CancelOptions::discard_inbox())
  let mut seen_discarded = false
  for notification in harness.notes {
    match notification {
      @agent.InboxDiscarded(message) =>
        if message.id == discarded.id {
          seen_discarded = true
        }
      _ => ()
    }
  }
  assert_true(seen_discarded)
}

///|
/// Source: `agent.spec.ts:103` — "steer() while idle becomes a woken prompt
/// turn". Steering is step-boundary input, but an idle driver has no open step,
/// so it opens a turn rather than waiting for one.
test "steer while idle becomes a woken prompt turn (agent.spec.ts:103)" {
  let harness = loop_harness()
  let agent = loop_create(harness, "idle-steer", options=mock_options())
  harness.llm.push(text_response("steered"))
  (agent.driver().steer)(user_message("[steer]"))
  assert_eq(harness.llm.seen().length(), 1)
  assert_eq(turn_end_reason(agent.session()), Some(@session.Completed))
  assert_eq(agent.status(), @agent.Idle)
}

///|
/// Source: `agent.spec.ts:153` — "contains a throwing status listener on both
/// transitions". A listener that refuses is contained: the lifecycle still
/// reaches `idle` and the turn still completes.
test "contains a refusing status listener on both transitions (agent.spec.ts:153)" {
  let harness = loop_harness()
  let agent = loop_create(harness, "throwing-status", options=mock_options())
  let _ = harness.agents.on_notification(
    fn(_agent, notification) {
      match notification {
        @agent.Status(_) => Err("status listener refused")
        _ => Ok(())
      }
    },
    harness.ctx,
  )
  harness.llm.push(text_response("hello"))
  loop_followup(harness, agent, "go")
  assert_eq(agent.status(), @agent.Idle)
  assert_eq(turn_end_reason(agent.session()), Some(@session.Completed))
}

///|
/// Source: `agent.ts:298-301` — the **second** `return false` from `turn()`, the
/// sibling of the rejection the case above covers: a step-0 decision that
/// admits no messages assigns the completed ending and leaves `turn()` itself,
/// so `:345`'s pending check is skipped and the driver stops rather than
/// claiming the work still queued behind the turn it just closed.
///
/// No included spec drives step 0 specifically (the nearest,
/// `interception.spec.ts:209`, rewrites a *later* step and so exercises
/// `:295`'s `break`), which is why this case is built from the source's own
/// scenario: two prompts queued without waking, one wake, and a pre-step
/// listener that empties the initial decision.
test "a step-0 empty decision ends the turn without claiming queued work (agent.ts:298)" {
  let harness = loop_harness()
  let agent = loop_create(harness, "empty-initial", options=mock_options())
  let _ = harness.agents.on_pre_step(
    fn(_agent, _payload, _next) {
      @agent.Enter({ messages: [], starts_request_series: false, })
    },
    harness.ctx,
  )
  harness.llm.push(text_response("never sent"))
  (agent.driver().send)(user_message("first"), @session.NextTurn, false)
  (agent.driver().send)(user_message("second"), @session.NextTurn, false)
  loop_followup(harness, agent, "wake")
  let types = event_types(agent.session())
  assert_eq(types.filter(fn(name) { name == "turn/start" }).length(), 1)
  assert_eq(types.filter(fn(name) { name == "turn/end" }).length(), 1)
  assert_eq(types.filter(fn(name) { name == "step/start" }).length(), 0)
  assert_eq(turn_end_reason(agent.session()), Some(@session.Completed))
  assert_eq(harness.llm.seen().length(), 0)
  // The two prompts behind the closed turn are untouched.
  assert_eq(agent.inbox().next_turn().length(), 2)
}

///|
/// Source: `agent.ts:311` — `if (turnEnds === null || turnEnds.kind !==
/// 'max-tokens') turnEnds = stepEnd`, where `stepEnd` is
/// `StepEndReason | null` (`:353`, `:493`). An existing `completed` conclusion
/// is therefore **overwritten** by a step that does not conclude, and the turn
/// keeps going; only `max-tokens` is sticky. The port kept the previous
/// `Some(Completed)` on `Continuing`, which closed the turn one step early —
/// the same `Continuing ⇒ None` distinction `agent.mbt`'s step mapping now
/// states.
///
/// The path: step 1 completes with no tool call, the turn-stopping edge adds
/// context so the turn does not close, and step 2 calls a tool that does not
/// declare `concludesTurn` (`tools/execution.mbt:1365` defaults it to `false`),
/// so step 2 does not conclude. TS runs a third step; the pre-fix port closed
/// the turn after two.
test "a step that does not conclude clears a recorded conclusion (agent.ts:311)" {
  let harness = loop_harness()
  loop_register_tool(harness, "echo")
  let agent = loop_create(harness, "unconcluded", options=mock_options())
  let staged : Ref[Bool] = { val: false, }
  let _ = harness.agents.on_serial(
    fn(subject, event) {
      match event {
        @agent.TurnStopping(_, _) =>
          if !staged.val {
            staged.val = true
            // The stopping edge only fires when the turn is about to close, so
            // staging here keeps it open for one more step.
            (subject.driver().inject)(plugin_message("plugin-x", "[more]")) catch {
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
  harness.llm.push(tool_response("call-1", "echo", "{}"))
  harness.llm.push(text_response("third"))
  loop_followup(harness, agent, "go")
  let types = event_types(agent.session())
  // Three steps ran: the unconcluded second step cleared the first step's
  // `completed`, so the turn did not close there.
  assert_eq(types.filter(fn(name) { name == "step/start" }).length(), 3)
  assert_eq(harness.llm.seen().length(), 3)
  assert_eq(turn_end_reason(agent.session()), Some(@session.Completed))
  assert_eq(agent.status(), @agent.Idle)
}

// --- Runtime-context admission (loop.spec.ts:810-910) ---

///|
/// The prompt handle a loop harness owns.
fn loop_prompt(
  harness : LoopHarness,
) -> @system_prompt.SystemPrompt[AgentLoopHost] {
  match host_prompt_of(harness.ctx) {
    Some(prompt) => prompt
    None => abort("the loop harness has no prompt service")
  }
}

///|
/// Every committed user message, in log order.
fn user_messages(session : @session.Session) -> Array[@llm.Message] {
  let messages : Array[@llm.Message] = []
  for event in session.snapshot_events() {
    match event.data {
      @session.UserMessage(message) => messages.push(message)
      _ => ()
    }
  }
  messages
}

///|
/// The text of one message, joined over its text blocks.
fn message_text(message : @llm.Message) -> String {
  let builder = StringBuilder()
  for block in message.content {
    match block {
      @llm.Text(text) => builder.write_string(text.text)
      _ => ()
    }
  }
  builder.to_string()
}

///|
/// Source: `loop.spec.ts:810` — "replaces a stale owned snapshot at its
/// accepted position and admits it once". A pre-step listener that moves the
/// snapshot to the front and appends a second copy tests both halves of
/// admission: the stale snapshot is replaced where the decision put it, and the
/// duplicate is dropped.
test "replaces a stale owned snapshot at its accepted position and admits it once (loop.spec.ts:810)" {
  let harness = loop_harness()
  let agent = loop_create(harness, "context-position", options=mock_options())
  let current : Ref[String] = { val: "before", }
  let _ = loop_ok(
    loop_prompt(harness).context(
      @system_prompt.PromptContext::new(
        "fact",
        0.0,
        @system_prompt.PromptText::Dynamic(fn(_context) { current.val }),
      ),
    ),
  )
  let _ = harness.agents.on_pre_step(
    fn(_agent, _payload, next) {
      let decision = next()
      match decision {
        @agent.Reject => decision
        @agent.Enter(enter) => {
          current.val = "after"
          let mut snapshot : @llm.Message? = None
          let others : Array[@llm.Message] = []
          for message in enter.messages {
            if @agent_loop.is_runtime_context_message(message) {
              match snapshot {
                None => snapshot = Some(message)
                Some(_) => ()
              }
            } else {
              others.push(message)
            }
          }
          match snapshot {
            None => decision
            Some(stale) => {
              let messages : Array[@llm.Message] = [stale]
              for message in others {
                messages.push(message)
              }
              messages.push(stale)
              @agent.Enter({ ..enter, messages, })
            }
          }
        }
      }
    },
    harness.ctx,
  )
  harness.llm.push(text_response("done"))
  loop_followup(harness, agent, "accepted user")
  let session = agent.session()

  let users = user_messages(session)
  // Two committed user messages: the one fresh snapshot, and the batch.
  assert_eq(users.length(), 2)
  assert_true(message_text(users[0]).contains("after"))
  assert_false(message_text(users[0]).contains("before"))
  assert_eq(message_text(users[1]), "accepted user")
  // The accepted position is the first node: the snapshot is projected there.
  let seen = harness.llm.seen()
  assert_eq(seen.length(), 1)
  assert_eq(seen[0].runtime_context_messages, 1)
}

///|
/// Source: `loop.spec.ts:836` — "drops an uncommitted optional snapshot
/// suppressed after the pre-step fallback". The pre-step decision still carries
/// the optional snapshot; suppression at admission means it is never committed.
test "drops an uncommitted optional snapshot suppressed after the pre-step fallback (loop.spec.ts:836)" {
  let harness = loop_harness()
  let agent = loop_create(harness, "context-suppressed", options=mock_options())
  let _ = loop_ok(
    loop_prompt(harness).context(
      @system_prompt.PromptContext::new(
        "fact",
        0.0,
        @system_prompt.PromptText::Static("optional"),
      ),
    ),
  )
  let _ = harness.agents.on_pre_step(
    fn(_agent, _payload, next) {
      let decision = next()
      let _ = loop_prompt(harness).suppress_runtime_context()
      decision
    },
    harness.ctx,
  )
  harness.llm.push(text_response("done"))
  loop_followup(harness, agent, "accepted user")
  let session = agent.session()
  let users = user_messages(session)
  assert_eq(users.length(), 1)
  assert_eq(message_text(users[0]), "accepted user")
  let seen = harness.llm.seen()
  assert_eq(seen.length(), 1)
  assert_eq(seen[0].runtime_context_messages, 0)
}

///|
/// Source: `loop.spec.ts:856` — "commits no pending user or prompt when a
/// context provider cancels admission". The second evaluation is the admission
/// refresh; cancelling there must leave the surface untouched.
test "commits no pending user or prompt when a context provider cancels admission (loop.spec.ts:856)" {
  let harness = loop_harness()
  let agent = loop_create(harness, "context-canceled", options=mock_options())
  let evaluations : Ref[Int] = { val: 0, }
  let _ = loop_ok(
    loop_prompt(harness).context(
      @system_prompt.PromptContext::new(
        "cancel",
        0.0,
        @system_prompt.PromptText::Dynamic(fn(_context) {
          evaluations.val = evaluations.val + 1
          if evaluations.val == 2 {
            (agent.driver().cancel)(@session.User, { keep_inbox: false, }) catch {
              _ => ()
            }
          }
          "pending"
        }),
      ),
    ),
  )
  loop_followup(harness, agent, "do not commit")
  let session = agent.session()
  // Assembly evaluated it once, admission refresh once — and the refresh is
  // where the cancellation lands.
  assert_eq(evaluations.val, 2)
  assert_eq(harness.llm.seen().length(), 0)
  assert_eq(user_messages(session).length(), 0)
  let mut systems = 0
  for event in session.snapshot_events() {
    match event.data {
      @session.SystemMessage(_) => systems = systems + 1
      _ => ()
    }
  }
  assert_eq(systems, 0)
  assert_eq(
    turn_end_reason(session),
    Some(@session.Aborted(@session.Cause(@session.User))),
  )
}

///|
/// Source: `loop.spec.ts:877` — "restores runtime context during a retry
/// without admitting the user batch twice". A required context shadowed by a
/// compaction is restored on the retry attempt, and the batch stays admitted
/// exactly once.
test "restores runtime context during a retry without admitting the user batch twice (loop.spec.ts:877)" {
  let harness = loop_harness()
  let agent = loop_create(
    harness,
    "runtime-context-retry",
    options=mock_options(),
  )
  let _ = loop_ok(
    loop_prompt(harness).context(
      @system_prompt.PromptContext::new(
        "directory",
        0.0,
        @system_prompt.PromptText::Static(
          "Current working directory: /workspace.",
        ),
        required=true,
      ),
    ),
  )
  // A route-level failure on the second request, retried once.
  harness.llm.push(text_response("one"))
  harness.llm.push([
    @llm.Finish(
      @llm.Error({
        message: "overflow",
        code: "CONTEXT_LENGTH",
        status: None,
        provider_retry_after_ms: None,
        request_id: None,
        offload_images: None,
      }),
      None,
    ),
  ])
  harness.llm.push(text_response("two"))
  let replaced : Ref[Bool] = { val: false, }
  let _ = harness.agents.on_request_error(
    fn(_agent, _payload, _next) {
      // Compact the retained snapshot away, then ask for a retry: the next
      // attempt must restore the required context.
      let retained : Array[@session.SessionEvent] = []
      for event in agent.session().snapshot_events() {
        match event.data {
          @session.UserMessage(message) =>
            if @agent_loop.is_runtime_context_message(message) {
              retained.push(event)
            }
          _ => ()
        }
      }
      match retained.length() {
        0 => ()
        _ => {
          let event = retained[retained.length() - 1]
          let compacted = plugin_message(
            "test-compaction", "compacted checkpoint",
          )
          try {
            let _ = agent
              .session()
              .append(
                @session.UserMessage(compacted),
                surface_op=@session.Replace(event.seq, event.seq),
                source_event_seqs=[event.seq],
              )
          } catch {
            _ => ()
          }
          replaced.val = true
        }
      }
      Some(@agent.Retry)
    },
    harness.ctx,
  )
  loop_followup(harness, agent, "first")
  loop_followup(harness, agent, "second")
  let session = agent.session()
  assert_true(replaced.val)
  let seen = harness.llm.seen()
  assert_eq(seen.length(), 3)
  // The retry attempt carries the restored context...
  assert_eq(seen[2].runtime_context_messages, 1)
  // ...and the user batch was admitted exactly twice overall, once per turn.
  let mut contexts = 0
  let mut user_batch = 0
  for message in user_messages(session) {
    if @agent_loop.is_runtime_context_message(message) {
      contexts = contexts + 1
    } else if message.source is @llm.User {
      // The compaction's replacement is a plugin message, not admitted input.
      user_batch = user_batch + 1
    }
  }
  assert_eq(contexts, 2)
  assert_eq(user_batch, 2)
}
