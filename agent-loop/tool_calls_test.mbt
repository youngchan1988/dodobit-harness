// The `agent-loop` tool-call scheduler suite.
//
// Ported from deepseek-harness
// `packages/core/agent-loop/tests/tool-calls.spec.ts` (780 lines, 21 `it()`
// cases: 10 ported here, 3 in `constants_test.mbt`, and the 8 enumerated
// below).
//
// # The shape of the port
//
// The spec drives a real `AgentLoop` plugin through a scripted `MockAdapter`
// and gates each tool body behind a promise the test resolves by hand. Nothing
// in that harness survives a synchronous port: `await until(...)`,
// `setTimeout`, `Promise.withResolvers`, and the `PtcRuntime` subclass all
// exist to interleave dispatches, and `tool_calls.mbt`'s file header records
// what the collapse costs. What replaces it here is a direct call: the suite
// builds the session, the agent registry, and the tool runtime, then hands one
// parsed batch to `@agent_loop.execute_tool_calls` inside
// `AgentRegistry::with_initiator`.
//
// # Cases ported, and the mechanical difference
//
// - `:119` an exclusive call between two parallel-safe calls forms a barrier —
//   the spec's `order` assertion is about start/end interleaving, and the
//   synchronous port produces the same sequence because it IS sequential.
// - `:223` commits `tool/result` in model order — structural here, since a
//   later call cannot settle first.
// - `:246` derived history pairs calls in model order.
// - `:376` `tools/pre-execute` and `tools/post-execute` observe model order.
// - `:399` additional contexts arrive in model order. The spec asserts
//   `lastResult < firstContext` by finding the runtime-context snapshot the
//   LOOP appends on the following step; this module has no step boundary, so
//   the port asserts the stronger local fact — the contexts are parked in
//   model order and no `user/message` reaches the log during the batch.
// - `:427` pre-execute denials and errors order without dispatching.
// - `:475` an already-aborted signal starts nothing.
// - `:538` abort between calls commits started results and parks the accepted
//   contexts. The spec cancels while two bodies are parked; the port cancels
//   from the `tools/post-execute` listener of the second call, which is the
//   same boundary — the first call has committed, the rest have not started.
// - `:606` a later exclusive barrier does not start after an abort.
// - `:735` a model-direct native call under PTC mode is denied with
//   `UNKNOWN_TOOL` and the tool body never runs.
//
// # Cases deleted, one by one
//
// - `:102` "runs parallel-safe siblings concurrently (all start before any
//   completes)" — there is no concurrency to observe.
// - `:146` "reclassifies pending calls after an exclusive barrier replaces
//   their tool" — the reclassification still happens (the mode is re-read
//   before every call) but the two `starts` it separates are not separable in
//   a serial run, so the spec's `until(started.length === 1)` milestone has no
//   counterpart.
// - `:187` "stops replenishing when a result observer makes the next call
//   exclusive" — same cause: a one-deep pool never replenishes.
// - `:267`, `:272`, `:281` — the cap's own validation. Ported, in
//   `constants_test.mbt`, where the resolver lives.
// - `:295` "starts at most the cap, replenishing as calls settle" — the cap
//   cannot bind a one-deep pool.
// - `:327` "maxParallelToolCalls: 1 is fully serial" — every run is serial, so
//   the configured value and the default are indistinguishable.
// - `:346` "applies the configured cap to every factory-created agent" — the
//   factory is the `AgentLoop` service's (stage 12), not this module's.
// - `:506` "skips dispatch and stops starting siblings when abort fires during
//   ordered pre-execute" — the spec's subject is a cancellation observed
//   BETWEEN the ordered pre-execute stage and the body. Stage 9 deleted the
//   pipeline's four cancellation re-checks (`tools/execution.mbt` file
//   header), so a pre-execute listener that aborts cannot stop its own call;
//   the port's boundary is between calls, which `:538` covers.
// - `:648` "stops new dispatches and drains started bodies before surfacing
//   the first failure" — it injects a failure by replacing the scheduler's own
//   `prepare`/`dispatch` methods, which the ported pipeline does not have; see
//   `tool_calls.mbt`'s file header for why a synchronous `execute` has no
//   in-flight sibling to drain.

///|
/// The host's service value vocabulary, so the context can resolve the
/// `systemPrompt` dependency `ToolRuntime` reads at construction. The same
/// shape `tools/support_test.mbt` uses.
enum LoopService {
  Prompt(@system_prompt.SystemPrompt[LoopService])
  Tools(@tools.ToolRuntime[LoopService])
}

///|
/// The `tools` handle a context holds. Used to read back what
/// `register_service` published, which is what makes the service value
/// observable rather than merely constructible.
fn loop_tools_of(
  ctx : @cordis.Context[LoopService],
) -> @tools.ToolRuntime[LoopService] {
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
/// The `systemPrompt` handle a context holds, or `None`.
fn loop_prompt_of(
  ctx : @cordis.Context[LoopService],
) -> @system_prompt.SystemPrompt[LoopService]? {
  @system_prompt.SystemPrompt::from_context(ctx, fn(service) {
    match service {
      Prompt(prompt) => Some(prompt)
      Tools(_) => None
    }
  })
}

///|
/// Everything one batch needs: the registries, the session it writes, and the
/// Agent whose initiator boundary `require_initiator` resolves inside.
struct BatchHarness {
  tools : @tools.ToolRuntime[LoopService]
  agents : @agent.AgentRegistry[LoopService]
  session : @session.Session
  agent : @agent.Agent[LoopService]
  /// The scope the step's tool admission resolves for.
  scope_key : @scope.ScopeKey
}

///|
/// Unwrap a call the test expects to succeed.
fn[T, E] batch_ok(result : Result[T, E]) -> T {
  match result {
    Ok(value) => value
    Err(_) => abort("unexpected rejection")
  }
}

///|
/// Build one batch harness. Source: `tool-calls.spec.ts:24-37` `harness`.
fn batch_harness(config? : @tools.ToolConfig) -> BatchHarness raise {
  let ctx : @cordis.Context[LoopService] = @cordis.Context::new()
  let prompt = batch_ok(@system_prompt.SystemPrompt::new(ctx))
  let _ = batch_ok(prompt.register(fn(prompt) { Prompt(prompt) }))
  let runtime = batch_ok(@tools.ToolRuntime::new(ctx, loop_prompt_of, config?))
  let _ = batch_ok(runtime.register_service(fn(runtime) { Tools(runtime) }))
  let tools = loop_tools_of(ctx)
  let store = @session.SessionStore::new()
  let id = @session.session_id("tool-calls")
  let session = store.create(id~)
  let agents = @agent.AgentRegistry::new(ctx)
  // A step's admission is resolved for the agent's scope, so the harness agent
  // is mounted under one, as the loop always mounts its own agents.
  let scoped = batch_ok(@scope.create_scope(ctx, @scope.ScopeKey::new()))
  let scope_key = @scope.scope_of(scoped.ctx()).unwrap()
  let agent = @agent.Agent::new(id~, session~, ctx=scoped.ctx())
  { tools, agents, session, agent, scope_key, }
}

///|
/// The two services `execute_tool_calls` reads, narrowed out of the harness.
fn batch_deps(harness : BatchHarness) -> @agent_loop.ToolLoopDeps[LoopService] {
  { tools: harness.tools, agents: harness.agents, }
}

///|
/// One model-order tool-call block.
fn call_block(
  id : String,
  name : String,
  arguments : String,
) -> @llm.ToolCallBlock {
  { id: @llm.tool_call_id(id), name, arguments, }
}

///|
/// One call whose arguments name a `id` field, the shape the spec's gated
/// fixtures read.
fn id_call(id : String, name : String, argument : String) -> @llm.ToolCallBlock {
  call_block(
    id,
    name,
    Json::object({ "id": Json::string(argument) }).stringify(),
  )
}

///|
/// The text a JSON value carries: a string verbatim, anything else rendered.
fn json_text(value : Json) -> String {
  match value {
    String(text) => text
    _ => value.stringify()
  }
}

///|
/// One string field of a call's parsed arguments.
fn argument_field(arguments : Json, field : String) -> String {
  match arguments {
    Object(fields) =>
      match fields.get(field) {
        Some(value) => json_text(value)
        _ => abort("missing argument \{field}")
      }
    _ => abort("arguments must be an object")
  }
}

///|
/// One content tool. Source: `tool-calls.spec.ts:71-95` `defineContentToolFixture`
/// use, narrowed to the shape these cases need.
fn content_tool(
  name : String,
  is_concurrency_safe : Bool,
  body : (Json) -> Array[@llm.ContentBlock] raise Error,
) -> @tools.ToolDefinition raise Error {
  @tools.define_content_tool_fixture({
    name,
    description: name,
    parameters: Json::object({}),
    timeout_ms: None,
    is_concurrency_safe: Some(fn(_arguments) { is_concurrency_safe }),
    present_call: None,
    present_result: None,
    finalize_content: None,
    execute: fn(arguments, _exec) raise { body(arguments) },
  })
}

///|
/// Register a tool the test expects to be accepted.
fn register_tool(harness : BatchHarness, tool : @tools.ToolDefinition) -> Unit {
  let _ = batch_ok(harness.tools.register(tool))
}

///|
/// Run one batch inside the harness's initiator boundary.
fn run_batch(
  harness : BatchHarness,
  calls : Array[@llm.ToolCallBlock],
  signal : @agent.CancelSignal,
  accept : (@llm.Message) -> Unit raise,
) -> @agent_loop.ToolCallOutcome raise Error {
  let deps = batch_deps(harness)
  // The step resolves its admission once; the batch dispatches through it.
  let tool_set = batch_ok(
    harness.tools.resolve(
      harness.scope_key,
      @agent.ModelSelection::{
        provider: "mock",
        model: "mock",
        reasoning_effort: None,
      },
      signal~,
    ),
  )
  harness.agents.with_initiator(harness.agent, fn() raise {
    @agent_loop.execute_tool_calls(deps, 1, 1, calls, signal, accept, tool_set~)
  })
}

///|
/// The durable call ids of one event kind, in log order.
fn event_call_ids(
  session : @session.Session,
  want_call : Bool,
) -> Array[String] {
  let ids : Array[String] = []
  for event in session.snapshot_events() {
    match event.data {
      ToolCall(data) => if want_call { ids.push(data.call_id.value) }
      ToolResult(data) => if !want_call { ids.push(result_call_id(data)) }
      _ => ()
    }
  }
  ids
}

///|
/// The durable results of one batch, in log order.
fn tool_results(session : @session.Session) -> Array[@session.ToolResultData] {
  let results : Array[@session.ToolResultData] = []
  for event in session.snapshot_events() {
    match event.data {
      ToolResult(data) => results.push(data)
      _ => ()
    }
  }
  results
}

///|
/// The call identity one tool-result event cites.
fn result_call_id(data : @session.ToolResultData) -> String {
  match data.message.tool_call_id {
    Some(call_id) => call_id.value
    None => ""
  }
}

///|
/// Whether one tool-result event is an error.
fn result_is_error(data : @session.ToolResultData) -> Bool {
  data.message.is_error.unwrap_or(false)
}

///|
/// The JSON text of a tool-result message's first content block.
fn tool_result_text(data : @session.ToolResultData) -> String {
  match data.message.content {
    [@llm.Text(text), ..] => text.text
    _ => ""
  }
}

///|
test "an exclusive call between two parallel-safe calls forms a barrier (tool-calls.spec.ts:119)" {
  let harness = batch_harness()
  let order : Array[String] = []
  register_tool(
    harness,
    content_tool("r", true, fn(arguments) {
      let id = argument_field(arguments, "id")
      order.push("r-start-\{id}")
      order.push("r-end-\{id}")
      [@llm.Text({ text: "r", })]
    }),
  )
  register_tool(
    harness,
    content_tool("w", false, fn(arguments) {
      order.push("w-\{argument_field(arguments, "id")}")
      [@llm.Text({ text: "w", })]
    }),
  )
  let signal = @agent.CancelSignal::new()
  let _ = run_batch(
    harness,
    [
      id_call("c1", "r", "A1"),
      id_call("c2", "w", "A2"),
      id_call("c3", "r", "A3"),
    ],
    signal,
    fn(_context) { () },
  )
  assert_eq(order, ["r-start-A1", "r-end-A1", "w-A2", "r-start-A3", "r-end-A3"])
}

///|
test "commits tool/result in model order (tool-calls.spec.ts:223)" {
  let harness = batch_harness()
  register_tool(
    harness,
    content_tool("p", true, fn(arguments) {
      [@llm.Text({ text: "done-\{argument_field(arguments, "id")}", })]
    }),
  )
  let signal = @agent.CancelSignal::new()
  let _ = run_batch(
    harness,
    [id_call("c1", "p", "1"), id_call("c2", "p", "2")],
    signal,
    fn(_context) { () },
  )
  assert_eq(event_call_ids(harness.session, false), ["c1", "c2"])
}

///|
test "derived history pairs calls in model order (tool-calls.spec.ts:246)" {
  let harness = batch_harness()
  register_tool(
    harness,
    content_tool("p", true, fn(arguments) {
      [@llm.Text({ text: "done-\{argument_field(arguments, "id")}", })]
    }),
  )
  let signal = @agent.CancelSignal::new()
  let _ = run_batch(
    harness,
    [id_call("c1", "p", "1"), id_call("c2", "p", "2")],
    signal,
    fn(_context) { () },
  )
  let derived : Array[String] = []
  for message in harness.session.derive_messages() {
    match message.tool_call_id {
      Some(call_id) => derived.push(call_id.value)
      None => ()
    }
  }
  assert_eq(derived, ["c1", "c2"])
}

///|
test "tools/pre-execute and tools/post-execute observe model call order (tool-calls.spec.ts:376)" {
  let harness = batch_harness()
  register_tool(
    harness,
    content_tool("p", true, fn(arguments) {
      [@llm.Text({ text: "done-\{argument_field(arguments, "id")}", })]
    }),
  )
  let pre : Array[String] = []
  let post : Array[String] = []
  let _ = harness.tools.register_pre_execute(fn(execution, next) raise {
    pre.push(execution.call_id.value)
    next()
  })
  let _ = harness.tools.register_post_execute(fn(pair, next) raise {
    post.push(pair.0.call_id.value)
    next()
  })
  let signal = @agent.CancelSignal::new()
  let _ = run_batch(
    harness,
    [id_call("c1", "p", "1"), id_call("c2", "p", "2"), id_call("c3", "p", "3")],
    signal,
    fn(_context) { () },
  )
  assert_eq(pre, ["c1", "c2", "c3"])
  assert_eq(post, ["c1", "c2", "c3"])
}

///|
test "injects additional contexts in model call order, not settlement order (tool-calls.spec.ts:399)" {
  let harness = batch_harness()
  register_tool(
    harness,
    content_tool("p", true, fn(arguments) {
      [@llm.Text({ text: "done-\{argument_field(arguments, "id")}", })]
    }),
  )
  let _ = harness.tools.register_post_execute(fn(pair, _next) {
    @tools.post_decision_accept_content(pair.1.content(), additional_contexts=[
      plugin_message("p", "ctx-\{pair.0.call_id.value}"),
    ])
  })
  let parked : Array[String] = []
  let signal = @agent.CancelSignal::new()
  let _ = run_batch(
    harness,
    [id_call("c1", "p", "1"), id_call("c2", "p", "2")],
    signal,
    fn(context) {
      match first_text(context) {
        Some(text) => parked.push(text)
        None => ()
      }
    },
  )
  assert_eq(parked, ["ctx-c1", "ctx-c2"])
  // No accepted context reached the log during the batch: the loop parks them
  // in the next-step inbox and only the NEXT step's boundary commits them.
  let committed = harness.session
    .snapshot_events()
    .filter(fn(event) {
      match event.data {
        UserMessage(message) =>
          match message.source {
            Named(_, _) => true
            _ => false
          }
        _ => false
      }
    })
  assert_eq(committed.length(), 0)
}

///|
test "orders pre-execute denials and errors without dispatching them (tool-calls.spec.ts:427)" {
  let harness = batch_harness()
  let started : Array[String] = []
  register_tool(
    harness,
    content_tool("p", true, fn(arguments) {
      started.push(argument_field(arguments, "id"))
      [@llm.Text({ text: "done", })]
    }),
  )
  let post : Array[String] = []
  let _ = harness.tools.register_pre_execute(fn(execution, next) raise {
    let call_id = execution.call_id.value
    if call_id == "c2" {
      return @tools.pre_decision_deny(
        "blocked by policy",
        info=@tools.tool_error_info(
          name="AutoReviewDeniedError",
          code="AUTO_REVIEW_DENIED",
          reason="exact scope was not authorized",
        ),
      )
    }
    if call_id == "c3" {
      raise @llm.harness_error("pre exploded", "PRE_EXPLODED")
    }
    next()
  })
  let _ = harness.tools.register_post_execute(fn(pair, next) raise {
    post.push(pair.0.call_id.value)
    next()
  })
  let signal = @agent.CancelSignal::new()
  let _ = run_batch(
    harness,
    [id_call("c1", "p", "1"), id_call("c2", "p", "2"), id_call("c3", "p", "3")],
    signal,
    fn(_context) { () },
  )
  assert_eq(started, ["1"])
  assert_eq(post, ["c1", "c2"])
  let results = tool_results(harness.session)
  assert_eq(results.map(fn(data) { result_call_id(data) }), ["c1", "c2", "c3"])
  assert_true(tool_result_text(results[1]).contains("blocked by policy"))
  match results[1].error {
    Some(error) => {
      assert_eq(error.name, "AutoReviewDeniedError")
      assert_eq(error.code, "AUTO_REVIEW_DENIED")
      assert_eq(error.reason, Some("exact scope was not authorized"))
    }
    None => abort("the denial must carry its error identity")
  }
  assert_true(tool_result_text(results[2]).contains("pre exploded"))
}

///|
test "starts no calls when the signal is already aborted (tool-calls.spec.ts:475)" {
  let harness = batch_harness()
  let started : Array[String] = []
  register_tool(
    harness,
    content_tool("p", true, fn(arguments) {
      started.push(argument_field(arguments, "id"))
      [@llm.Text({ text: "done", })]
    }),
  )
  let signal = @agent.CancelSignal::new()
  signal.abort()
  let _ = run_batch(
    harness,
    [id_call("c1", "p", "1"), id_call("c2", "p", "2")],
    signal,
    fn(_context) { () },
  )
  assert_eq(started, [])
  assert_eq(event_call_ids(harness.session, true), ["c1", "c2"])
  let results = tool_results(harness.session)
  assert_eq(results.map(fn(data) { result_call_id(data) }), ["c1", "c2"])
  for data in results {
    assert_true(result_is_error(data))
    match data.error {
      Some(error) => {
        assert_eq(error.name, "AbortError")
        assert_eq(error.code, @agent_loop.tool_aborted_before_dispatch)
      }
      None => abort("a skipped call must carry its error identity")
    }
  }
}

///|
test "stops starting siblings after abort, commits started results, and parks accepted contexts (tool-calls.spec.ts:538)" {
  let harness = batch_harness()
  let started : Array[String] = []
  register_tool(
    harness,
    content_tool("p", true, fn(arguments) {
      started.push(argument_field(arguments, "id"))
      [@llm.Text({ text: "done-\{argument_field(arguments, "id")}", })]
    }),
  )
  let signal = @agent.CancelSignal::new()
  let _ = harness.tools.register_post_execute(fn(pair, next) raise {
    let _ = next()
    if pair.0.call_id.value == "c2" {
      signal.abort()
    }
    @tools.post_decision_accept_content(pair.1.content(), additional_contexts=[
      plugin_message("p", "ctx-\{pair.0.call_id.value}"),
    ])
  })
  let parked : Array[String] = []
  let _ = run_batch(
    harness,
    [
      id_call("c1", "p", "1"),
      id_call("c2", "p", "2"),
      id_call("c3", "p", "3"),
      id_call("c4", "p", "4"),
    ],
    signal,
    fn(context) {
      match first_text(context) {
        Some(text) => parked.push(text)
        None => ()
      }
    },
  )
  assert_eq(started, ["1", "2"])
  assert_eq(event_call_ids(harness.session, true), ["c1", "c2", "c3", "c4"])
  let results = tool_results(harness.session)
  assert_eq(results.map(fn(data) { result_call_id(data) }), [
    "c1", "c2", "c3", "c4",
  ])
  for data in results[2:] {
    assert_true(result_is_error(data))
    match data.error {
      Some(error) =>
        assert_eq(error.code, @agent_loop.tool_aborted_before_dispatch)
      None => abort("a skipped call must carry its error identity")
    }
  }
  assert_eq(parked, ["ctx-c1", "ctx-c2"])
}

///|
test "does not start a later exclusive barrier after an abort (tool-calls.spec.ts:606)" {
  let harness = batch_harness()
  let started : Array[String] = []
  let exclusive : Array[String] = []
  register_tool(
    harness,
    content_tool("p", true, fn(arguments) {
      started.push(argument_field(arguments, "id"))
      [@llm.Text({ text: "done", })]
    }),
  )
  register_tool(
    harness,
    content_tool("x", false, fn(arguments) {
      exclusive.push(argument_field(arguments, "id"))
      [@llm.Text({ text: "x", })]
    }),
  )
  let signal = @agent.CancelSignal::new()
  let _ = harness.tools.register_post_execute(fn(pair, next) raise {
    let decision = next()
    if pair.0.call_id.value == "c1" {
      signal.abort()
    }
    decision
  })
  let _ = run_batch(
    harness,
    [id_call("c1", "p", "1"), id_call("c2", "p", "2"), id_call("c3", "x", "3")],
    signal,
    fn(_context) { () },
  )
  assert_eq(exclusive, [])
  assert_eq(event_call_ids(harness.session, true), ["c1", "c2", "c3"])
  let results = tool_results(harness.session)
  let last = results[results.length() - 1]
  assert_eq(result_call_id(last), "c3")
  assert_true(result_is_error(last))
  match last.error {
    Some(error) => {
      assert_eq(error.name, "AbortError")
      assert_eq(error.code, @agent_loop.tool_aborted_before_dispatch)
    }
    None => abort("a skipped call must carry its error identity")
  }
}

///|
test "denies a model-direct native-tool call under PTC mode (tool-calls.spec.ts:735)" {
  let harness = batch_harness(config={
    ..@tools.ToolConfig::new(),
    mode: @tools.Ptc,
  })
  harness.tools.mount_ptc_runtime(
    Some(
      @tools.ptc_runtime_seam(language="typescript", timeout={
        default_ms: 120000,
        max_ms: 120000,
      }),
    ),
  )
  let invoked : Ref[Bool] = { val: false, }
  register_tool(
    harness,
    content_tool("write", false, fn(_arguments) {
      invoked.val = true
      [@llm.Text({ text: "written", })]
    }),
  )
  let signal = @agent.CancelSignal::new()
  let _ = run_batch(
    harness,
    [
      call_block(
        "call-1",
        "write",
        Json::object({
          "file_path": Json::string("/tmp/test"),
          "content": Json::string("hello"),
        }).stringify(),
      ),
    ],
    signal,
    fn(_context) { () },
  )
  assert_false(invoked.val)
  let results = tool_results(harness.session)
  assert_eq(results.length(), 1)
  match results[0].error {
    Some(error) => {
      assert_eq(error.name, "ToolNotFoundError")
      assert_eq(error.code, "UNKNOWN_TOOL")
    }
    None => abort("the collapsed call must carry its error identity")
  }
}
// --- Step-failure recovery (tool-calls.spec.ts:725-790) ---
//
// Upstream injects a scheduler failure through `TOOL_RUNTIME_SCHEDULER`; the
// port's `ToolRuntime::execute` contains body failures as results, so the one
// failure it cannot contain is the initiating-agent lookup. Calling the driver
// outside `with_initiator` reaches exactly that boundary: the assistant message
// with its tool call is already committed, and the scheduler then fails before
// any `tool/call`.

///|
/// The committed events of the named types, in log order.
fn events_of(
  session : @session.Session,
  names : Array[String],
) -> Array[@session.SessionEvent] {
  let events : Array[@session.SessionEvent] = []
  for event in session.snapshot_events() {
    if names.contains(event.event_type()) {
      events.push(event)
    }
  }
  events
}

///|
/// The `agent/error` notifications the loop emitted.
fn error_notes(notes : Array[@agent.AgentNotification]) -> Array[String] {
  let messages : Array[String] = []
  for note in notes {
    match note {
      @agent.Error(_turn, _step, message) => messages.push(message)
      _ => ()
    }
  }
  messages
}

///|
/// Source: `tool-calls.spec.ts:725` — a step that fails after its assistant
/// message committed leaves the model's tool request unanswered. The loop
/// repairs it before closing the step: the conservative result is the LAST
/// event between the assistant message and `step/end`, and the original
/// scheduling failure is still what ends the turn.
test "keeps the scheduling failure and repairs pending tool results before step/end (tool-calls.spec.ts:725)" {
  let harness = loop_harness()
  loop_register_tool(harness, "probe")
  harness.llm.push(tool_response("c1", "probe", "{}"))
  let agent = loop_create(harness, "recovery-result", options=mock_options())
  // No initiator boundary: the scheduler cannot resolve the agent.
  (agent.driver().followup)(user_message("go"))
  let session = agent.session()

  let order = events_of(session, [
    "assistant/message", "tool/call", "tool/result", "step/end", "turn/end",
  ]).map(fn(event) { event.event_type() })
  // The scheduler failed before starting the call, so there is no tool/call.
  assert_eq(order, ["assistant/message", "tool/result", "step/end", "turn/end"])

  let results = events_of(session, ["tool/result"])
  assert_eq(results.length(), 1)
  match results[0].data {
    @session.ToolResult(data) => {
      assert_eq(data.message.role, @llm.Tool)
      assert_eq(data.message.is_error, Some(true))
      match data.error {
        Some(error) => {
          assert_eq(error.name, "ToolNotStartedError")
          assert_eq(error.code, @session.TOOL_NOT_STARTED)
        }
        None => abort("the repaired result must carry its error identity")
      }
      assert_true(data.message.id.value.contains("interrupted-tool-result-c1"))
    }
    _ => abort("expected a tool/result event")
  }
  // A never-started call cites no call event.
  assert_eq(results[0].source_event_seqs, None)
  // The scheduler's own failure is what the turn records.
  match turn_end_reason(session) {
    Some(@session.Error(failure)) => {
      assert_eq(failure.code, "UNKNOWN")
      assert_true(failure.message.contains("no initiating agent"))
    }
    _ => abort("expected an error turn ending")
  }
  assert_eq(error_notes(harness.notes).length(), 1)
  assert_eq(harness.warnings.length(), 0)
}

///|
/// Rejects a never-started recovery result, so the backfill write itself fails.
/// Upstream forces the same collision (`tool-calls.spec.ts:733`'s
/// `internal/dispatch` hook throws on `tool/result`); the port's append pipeline
/// offers plugin projections as the one data-level veto, and this definition is
/// it.
struct RepairRejectingProjection {}

///|
impl @session.SessionMessageProjection for RepairRejectingProjection with fn event_type(
  _self,
) {
  "tool/result"
}

///|
impl @session.SessionMessageProjection for RepairRejectingProjection with fn project(
  _self,
  event,
  _context,
) {
  match event.data {
    @session.ToolResult(data) =>
      match data.error {
        Some(error) =>
          if error.code == @session.TOOL_NOT_STARTED {
            Err("recovery result rejected")
          } else {
            Ok(Map([(event.seq, data.message)]))
          }
        None => Ok(Map([(event.seq, data.message)]))
      }
    _ => Ok(Map([]))
  }
}

///|
/// Source: `tool-calls.spec.ts:733` — "preserves the scheduler error when
/// recording recovery results also fails". The port keeps the original error as
/// the raised one (`LoopLlmError::Multiple` is not introduced) and reports the
/// failed repair on the warning sink.
test "preserves the scheduler error when recording recovery results also fails (tool-calls.spec.ts:733)" {
  let harness = loop_harness()
  let _ = harness.sessions.register_message_projection(RepairRejectingProjection::{
  })
  loop_register_tool(harness, "probe")
  harness.llm.push(tool_response("c1", "probe", "{}"))
  let agent = loop_create(
    harness,
    "recovery-write-failure",
    options=mock_options(),
  )
  (agent.driver().followup)(user_message("go"))
  let session = agent.session()

  // The repair was rejected, so no tool result reached the log...
  assert_eq(events_of(session, ["tool/result"]).length(), 0)
  // ...but the step still closed, in order.
  let order = events_of(session, ["assistant/message", "step/end", "turn/end"]).map(fn(
      event,
    ) {
      event.event_type()
    },
  )
  assert_eq(order, ["assistant/message", "step/end", "turn/end"])
  // The original failure keeps its type and facts.
  match turn_end_reason(session) {
    Some(@session.Error(failure)) => {
      assert_eq(failure.code, "UNKNOWN")
      assert_true(failure.message.contains("no initiating agent"))
    }
    _ => abort("expected an error turn ending")
  }
  let notes = error_notes(harness.notes)
  assert_eq(notes.length(), 1)
  assert_true(notes[0].contains("no initiating agent"))
  // One warning names the failed repair.
  assert_eq(harness.warnings.length(), 1)
  assert_true(
    harness.warnings[0].contains("pending tool results could not be recorded"),
  )
}

///|
/// Source: `tool-calls.spec.ts:749` — "isolates pending requests from child
/// agents and other sessions in the same scope". A recovery tracks only its own
/// session's events: a sibling session's turn boundary must not clear this
/// step's pending request.
test "isolates pending requests from other sessions in the same scope (tool-calls.spec.ts:749)" {
  let harness = loop_harness()
  loop_register_tool(harness, "probe")
  harness.llm.push(tool_response("c1", "probe", "{}"))
  let agent = loop_create(harness, "recovery-isolated", options=mock_options())
  let side = harness.sessions.create(id=@session.session_id("side-session"))
  // A session in the same store closes a turn as soon as this step's assistant
  // message lands. If the recovery observed it, its `turn/end` would discard
  // the pending call and the repair would be missing.
  let _ = harness.sessions.on_event(fn(
    subject,
    event,
  ) raise @session.SessionError {
    if subject.id() == side.id() {
      return
    }
    match event.data {
      @session.AssistantMessage(_) => {
        let _ = side.append(@session.TurnStart({ turn: 1, }))
        let _ = side.append(
          @session.TurnEnd({ turn: 1, reason: @session.Completed, }),
        )
      }
      _ => ()
    }
  })
  (agent.driver().followup)(user_message("go"))
  let session = agent.session()
  let results = events_of(session, ["tool/result"])
  assert_eq(results.length(), 1)
  match results[0].data {
    @session.ToolResult(data) =>
      match data.error {
        Some(error) => assert_eq(error.code, @session.TOOL_NOT_STARTED)
        None => abort("the repaired result must carry its error identity")
      }
    _ => abort("expected a tool/result event")
  }
  // The side session's own log is untouched by the recovery.
  assert_eq(events_of(side, ["tool/result"]).length(), 0)
}

///|
/// Accepts a repair result and rejects the model-visible one, so a *started*
/// call is left pending: its `tool/call` is committed, its result write fails,
/// and the recovery must close it as an unknown outcome.
struct StartedCallRejectingProjection {}

///|
impl @session.SessionMessageProjection for StartedCallRejectingProjection with fn event_type(
  _self,
) {
  "tool/result"
}

///|
impl @session.SessionMessageProjection for StartedCallRejectingProjection with fn project(
  _self,
  event,
  _context,
) {
  match event.data {
    @session.ToolResult(data) =>
      match data.error {
        // An error result is the recovery's own repair; a success result is
        // the one this projection refuses to record.
        Some(_) => Ok(Map([(event.seq, data.message)]))
        None => Err("tool result rejected")
      }
    _ => Ok(Map([]))
  }
}

///|
/// Source: `tool-calls.spec.ts:749`'s companion ordering case: a step that
/// fails after a call STARTED closes it as an unknown outcome, citing the call
/// event, before `step/end`. This is the full acceptance order
/// `assistant → tool/call → tool/result → step/end → turn/end`.
test "repairs a started call with its call seq before step/end (agent.ts:303)" {
  let harness = loop_harness()
  let _ = harness.sessions.register_message_projection(StartedCallRejectingProjection::{
  })
  loop_register_tool(harness, "probe")
  harness.llm.push(tool_response("c1", "probe", "{}"))
  let agent = loop_create(harness, "started-repair", options=mock_options())
  loop_followup(harness, agent, "go")
  let session = agent.session()

  let order = events_of(session, [
    "assistant/message", "tool/call", "tool/result", "step/end", "turn/end",
  ]).map(fn(event) { event.event_type() })
  assert_eq(order, [
    "assistant/message", "tool/call", "tool/result", "step/end", "turn/end",
  ])
  let results = events_of(session, ["tool/result"])
  assert_eq(results.length(), 1)
  match results[0].data {
    @session.ToolResult(data) => {
      assert_eq(data.message.is_error, Some(true))
      match data.error {
        Some(error) => {
          assert_eq(error.name, "ToolOutcomeUnknownError")
          assert_eq(error.code, @session.TOOL_OUTCOME_UNKNOWN)
        }
        None => abort("a started repair must carry its error identity")
      }
      assert_true(data.message.id.value.contains("interrupted-tool-result-c1"))
    }
    _ => abort("expected a tool/result event")
  }
  // The repair cites the call event it closes.
  let calls = events_of(session, ["tool/call"])
  assert_eq(calls.length(), 1)
  assert_eq(results[0].source_event_seqs, Some([calls[0].seq]))
  // The repair was recorded, so nothing was reported to the warning sink.
  assert_eq(harness.warnings.length(), 0)
  match turn_end_reason(session) {
    Some(@session.Error(failure)) => assert_eq(failure.code, "UNKNOWN")
    _ => abort("expected an error turn ending")
  }
}
