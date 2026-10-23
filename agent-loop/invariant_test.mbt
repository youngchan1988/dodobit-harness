// The request-reconstruction invariant's checks.
//
// Ported from deepseek-harness
// `packages/core/agent-loop/tests/invariant.spec.ts` (145 lines). The spec's
// harness registers the companion plugin and dispatches through
// `llm/stream`; the port calls `check_loop_request(session, request)` with the
// same two inputs the listener reads. The cases whose subject is the marker,
// the freeze, or the session-id field are listed in this file's header note in
// `invariant.mbt` and are not representable here.

///|
/// One request envelope with only the fields a loop-built request sets.
fn invariant_request(
  messages : Array[@llm.Message],
  model : String,
) -> @agent_loop.LoopRequest {
  {
    provider: "mock",
    model,
    reasoning_effort: None,
    temperature: None,
    max_tokens: None,
    stop: None,
    messages,
    tool_history: { tools: [], updates: [], },
    tools: None,
  }
}

///|
/// The spec's `requestSetup` (`invariant.spec.ts:25-36`): a turn with one user
/// message, a step boundary, and a folded header — and the derivation taken
/// *before* the step opened, which is the boundary the request must equal.
fn invariant_setup() -> (@session.Session, Array[@llm.Message]) raise {
  let store = @session.SessionStore::new()
  let session = store.create(id=@session.session_id("req-check"))
  let _ = session.append(@session.TurnStart({ turn: 1, }))
  let _ = session.append(
    @session.UserMessage(
      @llm.create_user_message(
        id=@llm.message_id("req-check-user"),
        content=[@llm.Text({ text: "hi", })],
        source=@llm.User,
      ),
    ),
    surface_op=@session.Append,
  )
  let boundary = session.derive_messages()
  let _ = session.append(@session.StepStart({ turn: 1, step: 1, }))
  let _ = session.append(
    @session.RequestHeader({
      header: {
        config: {
          provider: "mock",
          model: "m",
          reasoning_effort: None,
          temperature: None,
          max_tokens: None,
          stop: None,
        },
        adapter_defaults: None,
        tools: None,
      },
      reason: @session.Initial,
      starts_series: true,
    }),
  )
  (session, boundary)
}

///|
/// The spec's setup, with a refused session call reported as a test failure.
fn invariant_setup_value() -> (@session.Session, Array[@llm.Message]) {
  match (Ok(invariant_setup()) catch { error => Err(error) }) {
    Ok(value) => value
    Err(error) => abort("invariant setup failed: " + @llm.error_chain(error))
  }
}

///|
/// Source: `invariant.spec.ts:41` — "accepts a frozen request equal to the
/// boundary derivation and folded header".
test "accepts a request equal to the derivation and folded header (invariant.spec.ts:41)" {
  let (session, boundary) = invariant_setup_value()
  assert_eq(
    @agent_loop.check_loop_request(session, invariant_request(boundary, "m")),
    Ok(()),
  )
}

///|
/// Source: `invariant.spec.ts:52` — "includes context appended inside the open
/// step before dispatch": the comparison is against the *current* derivation,
/// not the boundary snapshot.
test "compares against the current derivation, not the boundary snapshot (invariant.spec.ts:52)" {
  let (session, _) = invariant_setup_value()
  let _ = session.append(
    @session.UserMessage(
      @llm.create_user_message(
        id=@llm.message_id("step-context"),
        content=[@llm.Text({ text: "[step context]", })],
        source=@llm.Named("x", @llm.Undeclared),
      ),
    ),
    surface_op=@session.Append,
  )
  assert_eq(
    @agent_loop.check_loop_request(
      session,
      invariant_request(session.derive_messages(), "m"),
    ),
    Ok(()),
  )
}

///|
/// Source: `invariant.spec.ts:64` — "requires the messages to equal the
/// boundary derivation exactly (no unlogged prefix)".
test "rejects an unlogged prefix or suffix (invariant.spec.ts:64)" {
  let (session, boundary) = invariant_setup_value()
  let extra = @llm.create_user_message(
    id=@llm.message_id("phantom"),
    content=[@llm.Text({ text: "<system-reminder>catalog</system-reminder>", })],
    source=@llm.User,
  )
  assert_eq(
    @agent_loop.check_loop_request(session, invariant_request(boundary, "m")),
    Ok(()),
  )
  let prefixed = boundary.copy()
  prefixed.insert(0, extra)
  assert_eq(
    @agent_loop.check_loop_request(session, invariant_request(prefixed, "m")),
    Err(
      "llm request for session \"req-check\" diverges from the dispatch-time durable derivation (log-reconstruction desync)",
    ),
  )
  let suffixed = boundary.copy()
  suffixed.push(extra)
  assert_eq(
    @agent_loop.check_loop_request(session, invariant_request(suffixed, "m")),
    Err(
      "llm request for session \"req-check\" diverges from the dispatch-time durable derivation (log-reconstruction desync)",
    ),
  )
}

///|
/// Source: `invariant.spec.ts:76` — "rejects message and header divergence".
/// The `system` arm of the TS case has no port (`LoopRequest` has no `system`
/// field), so the envelope arm is exercised through the model instead.
test "rejects a header divergence (invariant.spec.ts:76)" {
  let (session, boundary) = invariant_setup_value()
  assert_eq(
    @agent_loop.check_loop_request(
      session,
      invariant_request(boundary, "other"),
    ),
    Err(
      "llm request for session \"req-check\" diverges from the folded request header",
    ),
  )
  let with_stop : @agent_loop.LoopRequest = {
    ..invariant_request(boundary, "m"),
    stop: Some(["STOP"]),
  }
  assert_eq(
    @agent_loop.check_loop_request(session, with_stop),
    Err(
      "llm request for session \"req-check\" diverges from the folded request header",
    ),
  )
}

///|
/// Source: `invariant.spec.ts:81` — "rejects loop requests with no boundary or
/// header". Its two arms are `:86` (no step/start) and `:88` (no header).
test "rejects a request with no boundary or header (invariant.spec.ts:81)" {
  let store = @session.SessionStore::new()
  let session = store.create(id=@session.session_id("req-bare"))
  let _ = session.append(@session.TurnStart({ turn: 1, }))
  assert_eq(
    @agent_loop.check_loop_request(session, invariant_request([], "m")),
    Err("a loop-built request with no step/start in its session log"),
  )
  let _ = session.append(@session.StepStart({ turn: 1, step: 1, }))
  assert_eq(
    @agent_loop.check_loop_request(session, invariant_request([], "m")),
    Err("a loop-built request with no request/header event in its session log"),
  )
}

///|
/// Source: `invariant.ts:46-53` — the tools the request carries must equal the
/// folded header's tools, with an absent list reading as empty.
test "compares the tools the request carries against the folded header (invariant.ts:42)" {
  let (session, boundary) = invariant_setup_value()
  // The header carries no tools, so an empty tool list matches and a non-empty
  // one does not.
  let with_tools : @agent_loop.LoopRequest = {
    ..invariant_request(boundary, "m"),
    tools: Some([
      @llm.ToolSchema::{
        defer_loading: false,
        name: "echo",
        description: "echo",
        parameters: Json::object({}),
      },
    ]),
  }
  assert_eq(
    @agent_loop.check_loop_request(session, with_tools),
    Err(
      "llm request for session \"req-check\" diverges from the folded request header",
    ),
  )
  let empty_tools : @agent_loop.LoopRequest = {
    ..invariant_request(boundary, "m"),
    tools: Some([]),
  }
  assert_eq(@agent_loop.check_loop_request(session, empty_tools), Ok(()))
}
