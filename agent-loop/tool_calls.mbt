// Schedules one assistant step's tool calls in model order.
//
// Ported from deepseek-harness
// `packages/core/agent-loop/src/tool-calls.ts` (290 lines).
//
// # Deviations from the TS source, all deliberate
//
// **The scheduler is synchronous, so the pool is one call deep.**
// `tool-calls.ts:199-214` fills a bounded rolling pool and lets dispatches
// overlap: parallel-safe siblings all start before any completes (`:1-6`,
// `:102`), and `maxParallelToolCalls` caps how many are in flight. The chain's
// asynchronous strategy for this port is synchronous-first, and stage 9 already
// collapsed `ToolRuntimeScheduler`'s four staged methods into one
// `ToolRuntime::execute` call (`tools/execution.mbt` file header), so there is
// no dispatch to overlap and no pool to bound. Every call starts and settles
// in model order, one at a time. What that changes:
//
// - "parallel-safe siblings all start before any completes" becomes "siblings
//   start, and complete, in model order". The `tool-calls.spec.ts:102` case's
//   subject — simultaneous start — is gone; the three calls still run.
// - The rolling-pool cases (`:266-372`) lose their subject entirely: a cap
//   cannot bind when the pool never exceeds one. `resolve_max_parallel_tool_calls`
//   (`constants.mbt`) keeps the resolver and its rejection surface; nothing in
//   this module reads the cap.
// - Out-of-order settlement (`:222-263`) cannot arise, so model-order results
//   are structural rather than scheduled. The cases survive because their
//   ASSERTIONS are about committed order, which the port still guarantees.
//
// What is kept in full is everything the sync model can still observe: the
// model-order commit of `tool/result`, the ordered `tools/pre-execute` and
// `tools/post-execute` stages (they belong to `execute`, and stage 9 keeps
// them), additional contexts accepted in model order, the barrier
// reclassification (the mode is re-read before every call, so a live registry
// change is observed exactly as `:201-205` observes it), and the whole abort
// path.
//
// **The abort path is kept, because the port kept its signal.** Stage 9
// deleted cancellation from the tools package (`AbortSignal` has no
// synchronous counterpart there), but the agent package kept the CONTRACT the
// signal carries as `@agent.CancelSignal` (`agent/types.mbt:25-28`). This
// module is the boundary where that flag is still meaningful: a step whose
// signal is already aborted starts nothing and records a synthetic result for
// every call (`:238-243`, `:250-260`), and a signal that aborts between calls
// stops the loop and does the same for the remainder.
// `TOOL_ABORTED_BEFORE_DISPATCH` (`index.ts:469`) is therefore declared here
// rather than imported; see its own note.
//
// **A terminal scheduler failure has no counterpart.** `:232-236` catches a
// failed dispatch, drains every in-flight sibling, and rethrows the FIRST
// failure without fabricating results. A synchronous `execute` reports a body
// failure as a `ToolExecutionResult` (`tools/execution.mbt` — the registry
// "contains expected failures as results"), and the one failure it cannot
// contain is a registry invariant violation, which raises out of `execute` with
// nothing in flight to drain. `tool-calls.spec.ts:648`'s injected scheduler
// failure is therefore unreachable here and is deleted; the case's successor is
// that a raising `execute` propagates to the turn boundary unchanged, which
// `agent.mbt`'s error containment covers.
//
// **The step's admission is an argument, not a scheduler field.** rc.3 hands
// `tools.execute` the step's `toolSet` together with the calls
// (`agent.ts:583-586`, `9d0c97b9d2`); the port's scheduler takes it as
// `tool_set` and threads it to `execution_mode` and `execute`, so the same set
// that decided the step's declarations also decides classification and
// dispatch. A tool the set withheld answers `UNKNOWN_TOOL` on both.
//
// **`ctx` is resolved into its two services by the caller.** `:68` and
// `:131` reach `ctx.agents` and `ctx.tools` through Cordis's service proxies.
// The port's `Context[V]` needs a host-supplied narrowing resolver at each
// read (`ToolRuntime::from_context`, `AgentRegistry::from_context`), so
// `ToolLoopDeps` carries the two already-narrowed services instead of the
// context. That also makes the module testable without a live context.
//
// **`ToolExecutionInput.arguments` is the parsed JSON.** `:104-111`
// `parseArguments` keeps an unparsable argument string as text and maps the
// empty string to `{}`. The port's `arguments` field is already `Json`
// (`tools/types.mbt`), so `parse_arguments` returns `Json` and the
// string-preserving arm produces `Json::string(raw)`, which is the same value
// the TS arm produces.

///|
/// Canonical error code for cancellation before a tool body was invoked.
/// Source: `packages/core/tools/src/index.ts:469` `TOOL_ABORTED_BEFORE_DISPATCH`.
///
/// Declared here, not imported: stage 9 deleted both cancellation codes with
/// the cancellation machinery they belonged to (`tools/execution.mbt` file
/// header, "Cancellation is deleted, not ported"), while the agent package
/// kept the signal contract this module honours. The value is the TS one.
pub let tool_aborted_before_dispatch : String = "ABORTED_BEFORE_DISPATCH"

///|
/// The model-facing text of a call skipped after cancellation.
/// Source: `:254` — `'Error: tool call aborted before dispatch'`.
pub let tool_aborted_before_dispatch_text : String = "Error: tool call aborted before dispatch"

///|
/// The two services one batch needs, already narrowed out of the loop context.
/// See the file header for why the caller resolves them.
pub(all) struct ToolLoopDeps[V] {
  /// The registry that owns the tools and their execution pipeline.
  tools : @tools.ToolRuntime[V]
  /// The registry that supplies the initiating Agent whose session is written.
  agents : @agent.AgentRegistry[V]
}

///|
/// One tool call after argument parsing, ready to schedule.
/// Source: `:21-24` `PlannedCall`.
priv struct PlannedCall {
  block : @llm.ToolCallBlock
  exec : @tools.ToolExecutionInput
}

///|
/// One scheduler group outcome, including a drained cancellation.
/// Source: `:34-39` `GroupOutcome`.
priv struct GroupOutcome {
  consumed : Int
  aborted : Bool
  /// Whether any committed result carried `concludesTurn`.
  concluded : Bool
}

///|
/// The outcome of one whole batch. Source: `:67` — the resolved
/// `Promise<{ concluded: boolean }>`.
pub(all) struct ToolCallOutcome {
  /// Whether any committed result carried `concludesTurn`.
  concluded : Bool
}

///|
/// Parse model arguments, preserving invalid JSON as text and mapping empty
/// input to `{}`. Source: `:105-111` `parseArguments`.
fn parse_arguments(raw : String) -> Json {
  if raw.length() == 0 {
    return Json::object({})
  }
  @json.parse(raw) catch {
    _ => Json::string(raw)
  }
}

///|
/// The scope key of the agent whose tools are being run. TS passes the
/// `Scoped<Agent>` itself (`:77`); the port passes the scope the agent is
/// mounted under, which is the same narrowing `@scope.scope_of` performs for
/// every other scoped dispatch.
fn[V] agent_scope_key(agent : @agent.Agent[V]) -> @scope.ScopeKey? {
  @scope.scope_of(agent.ctx())
}

///|
/// Schedule one assistant step's tool calls by their live concurrency mode.
///
/// Ordinary completion and abort commit started-call results in order. Abort
/// records synthetic results for unstarted calls.
///
/// - `deps` — the tool registry and the agent registry that supplies the
///   initiating Agent.
/// - `turn` / `step` — the owning durable boundary.
/// - `tool_calls` — assistant calls in model order.
/// - `signal` — the cooperative cancellation flag shared by the step.
/// - `accept_context` — accepts committed result context for the next step
///   boundary.
/// - `tool_set` — the owning step's admission; every call is classified and
///   dispatched through it, so a tool the step's conditions withheld answers
///   `UNKNOWN_TOOL` instead of running.
/// - `ids` — message-id source for the appended result messages.
///
/// Source: `:60-102` `executeToolCalls` as `tools.execute({ calls, …, toolSet })`
/// (`agent.ts:583-586`, rc.3 `9d0c97b9d2`).
pub fn[V] execute_tool_calls(
  deps : ToolLoopDeps[V],
  turn : Int,
  step : Int,
  tool_calls : Array[@llm.ToolCallBlock],
  signal : @agent.CancelSignal,
  accept_context : (@llm.Message) -> Unit raise,
  tool_set~ : @tools.ResolvedToolSet,
  ids? : MessageIdSource,
) -> ToolCallOutcome raise {
  let agent = deps.agents.require_initiator()
  let session = agent.session()
  let scope_key = agent_scope_key(agent)
  let ids = ids.unwrap_or(message_id_source(prefix="tool-result"))
  let planned : Array[PlannedCall] = []
  for block in tool_calls {
    planned.push({
      block,
      exec: @tools.tool_execution_input(
        call_id=block.id,
        name=block.name,
        arguments=parse_arguments(block.arguments),
        agent?=scope_key,
      ),
    })
  }
  let mut next = 0
  let mut concluded = false
  while next < planned.length() {
    // Commit before classifying again so registry changes affect unstarted
    // calls. Source: `:86` — the comment on the same statement.
    let first = planned[next]
    let mode = deps.tools.execution_mode(first.exec, tool_set~).kind()
    let group = if mode == "parallel" {
      planned[next:].to_owned()
    } else {
      [first]
    }
    let outcome = run_group(
      deps, session, ids, turn, step, group, mode, signal, accept_context, tool_set,
    )
    next = next + outcome.consumed
    concluded = concluded || outcome.concluded
    if outcome.aborted {
      for index = next; index < planned.length(); index = index + 1 {
        append_skipped_tool_call(session, ids, turn, step, planned[index].block)
      }
      return { concluded, }
    }
  }
  { concluded, }
}

///|
/// Run one exclusive barrier or parallel pool.
///
/// Later calls are reclassified before start; an exclusive reclassification
/// stops the pool and remains for the caller's next barrier. Results and
/// contexts commit in model order. Abort stops starts, commits started calls,
/// accepts their contexts, and records synthetic results for the rest.
/// Source: `:122-247` `runGroup`.
fn[V] run_group(
  deps : ToolLoopDeps[V],
  session : @session.Session,
  ids : MessageIdSource,
  turn : Int,
  step : Int,
  group : Array[PlannedCall],
  mode : String,
  signal : @agent.CancelSignal,
  accept_context : (@llm.Message) -> Unit raise,
  tool_set : @tools.ResolvedToolSet,
) -> GroupOutcome raise {
  let mut started = 0
  let mut committed = 0
  let mut aborted = signal.is_aborted()
  let mut concluded = false
  let mut index = 0
  while index < group.length() && !aborted {
    let call = group[index]
    // `:201-205` — re-read the mode before every start, so a registry change a
    // previous call committed can turn the rest of the pool into a barrier.
    if index > 0 &&
      mode == "parallel" &&
      deps.tools.execution_mode(call.exec, tool_set~).kind() != "parallel" {
      break
    }
    let call_seq = append_tool_call(session, turn, step, call.block)
    started = started + 1
    let result = deps.tools.execute(call.exec, tool_set~)
    append_tool_result(session, ids, turn, step, call.block, result, call_seq)
    for context in result.additional_contexts().unwrap_or([]) {
      accept_context(context)
    }
    concluded = concluded || result.concludes_turn()
    committed = committed + 1
    index = index + 1
    // Abort may arrive while the body or the ordered commit runs.
    if signal.is_aborted() {
      aborted = true
    }
  }
  if aborted {
    // Started calls and accepted context settle first; every remaining model
    // call then receives an ordered synthetic result.
    for index = started; index < group.length(); index = index + 1 {
      append_skipped_tool_call(session, ids, turn, step, group[index].block)
    }
    return { consumed: group.length(), aborted: true, concluded, }
  }
  // `:245` — unreachable in TS; the sync port asserts it structurally by
  // committing inside the same iteration that starts a call.
  let _ = committed
  { consumed: started, aborted: false, concluded, }
}

///|
/// Append the durable call/result pair for a model call skipped after
/// cancellation. Source: `:250-260` `appendSkippedToolCall`.
fn append_skipped_tool_call(
  session : @session.Session,
  ids : MessageIdSource,
  turn : Int,
  step : Int,
  block : @llm.ToolCallBlock,
) -> Unit raise {
  let call_seq = append_tool_call(session, turn, step, block)
  let result = @tools.tool_execution_failure(
    error=@tools.tool_failure(
      message="tool call aborted before dispatch",
      info=@tools.tool_error_info(
        name="AbortError",
        code=tool_aborted_before_dispatch,
      ),
    ),
    content=[@llm.Text({ text: tool_aborted_before_dispatch_text, })],
  )
  append_tool_result(session, ids, turn, step, block, result, call_seq)
}

///|
/// Append a started call and return the event seq that its result must cite.
/// Source: `:263-266` `appendToolCall`.
fn append_tool_call(
  session : @session.Session,
  turn : Int,
  step : Int,
  block : @llm.ToolCallBlock,
) -> @session.SessionSeq raise {
  let event = session.append(
    ToolCall({
      turn,
      step,
      call_id: block.id,
      name: block.name,
      arguments: block.arguments,
    }),
  )
  event.seq
}

///|
/// Project the tool-side error identity into the session's own.
fn session_error_info(info : @tools.ToolErrorInfo) -> @session.ToolErrorInfo {
  { name: info.name, code: info.code, reason: info.reason, }
}

///|
/// Append a model-ordered result linked to its call event.
/// Source: `:269-290` `appendToolResult`.
fn append_tool_result(
  session : @session.Session,
  ids : MessageIdSource,
  turn : Int,
  step : Int,
  block : @llm.ToolCallBlock,
  result : @tools.ToolExecutionResult,
  call_seq : @session.SessionSeq,
) -> Unit raise {
  let message = @llm.create_tool_result_message(id=ids(), input={
    call_id: block.id,
    content: result.content(),
    is_error: result.is_error(),
  })
  let error = match result.error() {
    Some(failure) => failure.info.map(session_error_info)
    None => None
  }
  let _ = session.append(
    ToolResult({
      turn,
      step,
      message,
      error,
      // The tool's private presentation payload (e.g. a result-time diff),
      // persisted so a UI bridge reproduces the card on replay.
      meta: result.meta(),
    }),
    surface_op=Append,
    source_event_seqs=[call_seq],
  )
}
