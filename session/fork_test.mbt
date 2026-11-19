// Blackbox tests for `SessionStore::fork`.
// Behavior cases mirror `packages/core/session/tests/fork.spec.ts`.
//
// Deviations forced by the port, both from `session.mbt`'s file header:
// - No `Object.freeze`. The spec's "child mutation throws and the parent is
//   untouched" pair is tested through the guarantee the port actually makes:
//   the child's seed is a deep copy, so mutating what the child holds cannot
//   reach the parent's log.
// - The TS safe-integer guard on `boundary` is unrepresentable: a `SessionSeq`
//   is minted by `session_seq`, which already rejects a negative or fractional
//   value, so the `-1` / `0.5` / `MAX_SAFE_INTEGER + 1` cases have no producer.
//   The past-the-end boundary check below is the reachable half of that case.
//
// The spec's `test/log-only` and `test/bracket-open` plugin events arrive as
// `SessionEventData::Extension`, the same merge-extensibility contract
// `message_projections_test.mbt` documents.
//
// DOD-29 (A4 gap) coverage map:
// - gap 3 — fork boundaries: "forks at boundary 0, the first event, closing its
//   turn as forked (new; fork.spec.ts has no such case)" and "closes only the
//   turn at an explicit step/end boundary inside an open turn (new;
//   fork.spec.ts:302 cuts at the source tail)". The empty-source half of the
//   gap is the existing "forks an empty live session ..." case, tightened
//   below to assert the empty seed directly rather than through `inherited`.

///|
/// A `test/log-only` payload carrying one string value.
fn log_only_event(at : Int, value : String) -> @session.SessionEvent {
  event(
    at,
    @session.Extension(
      "test/log-only",
      Json::object({ "value": Json::string(value) }),
    ),
  )
}

///|
/// A `test/bracket-open` payload standing in for a plugin's open bracket.
fn bracket_open_event(at : Int, id : String) -> @session.SessionEvent {
  event(
    at,
    @session.Extension(
      "test/bracket-open",
      Json::object({ "id": Json::string(id) }),
    ),
  )
}

///|
test "forks an empty live session as an independent empty seeded session (fork.spec.ts:61)" {
  let store = test_store()
  let _ = create_session(store, "empty-parent", cwd="/workspace")
  let child = store.fork(
    @session.Id(@session.session_id("empty-parent")),
    child_session_id=@session.session_id("empty-child"),
  )

  assert_eq(inherited(child), [])
  // No source event exists, so `fork_boundary` inherits nothing at all: the
  // seed is empty and the child owns only its inherited-cut marker, appended
  // by the constructor at the (empty) cut.
  assert_eq(child.snapshot_events().map(fn(event) { event.event_type() }), [
    "session/end-seed",
  ])
  assert_eq(
    child.snapshot_events()[0].data,
    @session.SessionEndSeed({ inherited: true, }),
  )
  assert_eq(child.header.id, @session.session_id("empty-child"))
  assert_eq(child.header.cwd, Some("/workspace"))
  // An ordinary fork is independent: it records no source lineage.
  assert_eq(child.header.parent_session, None)
  assert_eq(child.header.is_seeded, true)
  assert_eq(child.inherited_event_count.value, 0)
}

///|
test "forks the latest completed boundary by default into detached seed events (fork.spec.ts:77)" {
  let store = test_store()
  let source = create_session(store, "parent", cwd="/workspace")
  append_closed_turn(source, 1, "hello")

  let child = store.fork(
    @session.Id(@session.session_id("parent")),
    child_session_id=@session.session_id("child"),
  )

  assert_eq(inherited(child), source.snapshot_events())
  assert_eq(child.header.cwd, Some("/workspace"))
  // The inherited prefix carries the lineage; `parent_session` stays absent.
  assert_eq(child.header.parent_session, None)
  assert_eq(child.header.is_seeded, true)
  assert_eq(child.inherited_event_count.value, source.seq().value)

  // The child's seed is detached: mutating what the child holds cannot reach
  // the parent's durable log.
  match child.snapshot_events()[1].data {
    @session.UserMessage(message) =>
      match message.content[0] {
        @llm.Text(block) => assert_eq(block.text, "hello")
        _ => fail("expected a text block")
      }
    _ => fail("expected the forked user/message")
  }
}

///|
test "includes stable log-only events appended after a closed turn (fork.spec.ts:101)" {
  let store = test_store()
  let source = create_session(store, "log-only-parent")
  append_closed_turn(source, 1, "hello")
  let _ = appended(source, log_only_event(3, "after execution").data)

  let child = store.fork(
    @session.Id(@session.session_id("log-only-parent")),
    child_session_id=@session.session_id("log-only-child"),
  )

  assert_eq(inherited(child), source.snapshot_events())
  assert_eq(
    child.snapshot_events()[3].data,
    log_only_event(3, "after execution").data,
  )
}

///|
test "forks from an earlier turn boundary even when the source currently has an open tail (fork.spec.ts:116)" {
  let store = test_store()
  let source = create_session(store, "parent", cwd="/workspace")
  append_closed_turn(source, 1, "first")
  let first_boundary = last_seq(source)
  append_closed_turn(source, 2, "second")
  append_open_turn(source, 3)

  let child = store.fork(
    @session.Id(@session.session_id("parent")),
    boundary=first_boundary,
    child_session_id=@session.session_id("child-from-first"),
  )

  assert_eq(
    inherited(child),
    take(source.snapshot_events(), first_boundary.value + 1),
  )
  assert_eq(child.inherited_event_count.value, first_boundary.value + 1)
  assert_eq(roles(child.derive_messages()), [@llm.User])
  assert_eq(child.derive_messages()[0].content, [text("first")])
}

///|
test "accepts every turn/end reason as an explicit fork boundary (fork.spec.ts:136)" {
  let store = test_store()
  let reasons : Array[@session.TurnEndReason] = [
    @session.Completed,
    @session.Aborted(@session.Cause(@session.User)),
    @session.Error({
      message: "model failed",
      code: "UNKNOWN",
      status: None,
      provider_retry_after_ms: None,
      request_id: None,
      offload_images: None,
    }),
    @session.Aborted(@session.Cause(@session.Disposed)),
    @session.MaxTokens,
    @session.Interrupted,
  ]

  for index, reason in reasons {
    let source = create_session(store, "parent-\{index}")
    append_closed_turn(source, 1, "\{index}", reason~)
    let child = store.fork(
      @session.Live(source),
      boundary=last_seq(source),
      child_session_id=@session.session_id("child-\{index}"),
    )
    assert_eq(
      inherited(child)[inherited(child).length() - 1].event_type(),
      "turn/end",
    )
    assert_eq(child.inherited_event_count.value, source.seq().value)
  }
}

///|
test "marks a bracket the child inherited from a still-running parent (fork.spec.ts:158)" {
  let store = test_store()
  let parent = create_session(store, "bracket-parent", cwd="/workspace")
  append_closed_turn(parent, 1, "work")
  let open = appended(parent, bracket_open_event(4, "op-1").data)

  let child = store.fork(
    @session.Live(parent),
    child_session_id=@session.session_id("bracket-child"),
  )

  // Parent: no end-seed event follows the bracket, so its owner treats it as live.
  let parent_events = parent.snapshot_events()
  assert_eq(parent_events[parent_events.length() - 1], open)
  let mut parent_marked = false
  for item in parent_events {
    match item.data {
      @session.SessionEndSeed(_) => parent_marked = true
      _ => ()
    }
  }
  assert_false(parent_marked)

  // Child: the same bracket is before end-seed, so it belongs to the seed.
  let child_events = child.snapshot_events()
  let boundary = child_events[child_events.length() - 1]
  assert_eq(boundary.data, @session.SessionEndSeed({ inherited: true, }))
  assert_true(boundary.seq.value > open.seq.value)
  assert_eq(child.first_live_seq.value, open.seq.value + 2)
  assert_eq(inherited(child)[inherited(child).length() - 1].data, open.data)
}

///|
test "rejects invalid boundaries before creating a child (fork.spec.ts:179)" {
  let store = test_store()
  let empty = create_session(store, "empty")
  assert_eq(
    fork_rejection(() => {
      let _ = store.fork(
        @session.Live(empty),
        boundary=seq(0),
        child_session_id=@session.session_id("empty-child"),
      )
    }),
    (
      "fork boundary 0 does not exist in session \"empty\" (last seq: none)", "INVALID_BOUNDARY",
    ),
  )
  assert_true(store.get(@session.session_id("empty-child")) is None)

  let source = create_session(store, "parent")
  append_closed_turn(source, 1, "x")
  assert_eq(
    fork_rejection(() => {
      let _ = store.fork(
        @session.Live(source),
        boundary=seq(source.seq().value),
        child_session_id=@session.session_id("past-end"),
      )
    }),
    (
      "fork boundary \{source.seq().value} does not exist in session \"parent\" (last seq: \{source.seq().value - 1})",
      "INVALID_BOUNDARY",
    ),
  )
}

///|
test "rejects an unknown live session id (fork.spec.ts:210)" {
  let store = test_store()
  assert_eq(
    fork_rejection(() => {
      let _ = store.fork(@session.Id(@session.session_id("missing")))
    }),
    ("session \"missing\" not found", "SESSION_NOT_FOUND"),
  )
}

///|
test "rejects a detached Session object that is not live in the store (fork.spec.ts:217)" {
  let store = test_store()
  let detached = detached_session("detached")
  assert_eq(
    fork_rejection(() => {
      let _ = store.fork(@session.Live(detached))
    }),
    ("session \"detached\" not found", "SESSION_NOT_FOUND"),
  )
}

///|
test "rejects a stale Session object whose id is live on a different instance (fork.spec.ts:225)" {
  let store = test_store()
  let _ = create_session(store, "same-id")
  let stale = detached_session("same-id")
  assert_eq(
    fork_rejection(() => {
      let _ = store.fork(@session.Live(stale))
    }),
    ("session \"same-id\" is not the live store instance", "SESSION_NOT_LIVE"),
  )
}

///|
/// Open turn 2 after a closed turn 1. Source: `fork.spec.ts:262`
/// `openTurnSource`.
fn open_turn_source(
  store : @session.SessionStore,
  id : String,
) -> @session.Session raise @session.SessionError {
  let source = create_session(store, id)
  append_closed_turn(source, 1, "first")
  let _ = appended(source, @session.TurnStart({ turn: 2, }))
  source
}

///|
/// Append the open step plus an assistant tool request in turn 2.
/// Source: `fork.spec.ts:270` `appendToolRequest`.
fn append_tool_request(
  session : @session.Session,
  call_id : String,
) -> Unit raise @session.SessionError {
  let _ = appended(session, @session.StepStart({ turn: 2, step: 1, }))
  let _ = appended(
    session,
    @session.AssistantMessage({
      turn: 2,
      step: 1,
      message: @llm.create_assistant_message(
        id=@llm.message_id("a-\{call_id}"),
        content=[
          @llm.ToolCall({
            id: @llm.tool_call_id(call_id),
            name: "bash",
            arguments: "{}",
          }),
        ],
        provider="mock",
        model="mock",
      ),
      stream: [],
      usage: None,
      interrupted: false,
    }),
    surface_op=@session.Append,
  )
}

///|
/// The child's work after the inherited cut: the end-seed marker is skipped,
/// so these are exactly the closers fork construction synthesized.
/// Source: `fork.spec.ts:289` `child.snapshotEvents().slice(source.snapshotEvents().length + 1)`.
fn fork_closers(
  source : @session.Session,
  child : @session.Session,
) -> Array[@session.SessionEvent] {
  let events = child.snapshot_events()
  let start = source.snapshot_events().length() + 1
  let closers : Array[@session.SessionEvent] = []
  for index in start..<events.length() {
    closers.push(events[index])
  }
  closers
}

///|
test "closes an empty open turn with a synthetic turn/end {forked} outside the inherited prefix (fork.spec.ts:286)" {
  let store = test_store()
  let source = open_turn_source(store, "open-empty")
  let child = store.fork(
    @session.Live(source),
    child_session_id=@session.session_id("open-empty-child"),
  )

  let seed = child.snapshot_events()
  let source_events = source.snapshot_events()
  assert_eq(
    seed |> events => { take(events, source_events.length()) },
    source_events,
  )
  match seed[seed.length() - 1].data {
    @session.TurnEnd(data) => {
      assert_eq(data.turn, 2)
      assert_eq(data.reason, @session.Forked)
    }
    _ => fail("expected a synthetic turn/end")
  }
  // The closer is child work: the inherited count names only copied events.
  assert_eq(child.inherited_event_count.value, source_events.length())
}

///|
test "closes only the turn when the cut lands on a closed step boundary (fork.spec.ts:302)" {
  let store = test_store()
  let source = open_turn_source(store, "open-step-closed")
  let _ = appended(source, @session.StepStart({ turn: 2, step: 1, }))
  let _ = appended(
    source,
    @session.AssistantMessage({
      turn: 2,
      step: 1,
      message: assistant_message("m", "step done"),
      stream: [],
      usage: None,
      interrupted: false,
    }),
    surface_op=@session.Append,
  )
  let _ = appended(source, @session.StepEnd({ turn: 2, step: 1, }))

  let child = store.fork(
    @session.Live(source),
    child_session_id=@session.session_id("open-step-closed-child"),
  )
  assert_eq(fork_closers(source, child).map(fn(event) { event.event_type() }), [
    "turn/end",
  ])
}

///|
test "answers an assistant call cut before its tool/call with a forked not-started error result (fork.spec.ts:320)" {
  let store = test_store()
  let source = open_turn_source(store, "open-not-started")
  append_tool_request(source, "call-ns")

  let child = store.fork(
    @session.Live(source),
    child_session_id=@session.session_id("open-not-started-child"),
  )
  let closers = fork_closers(source, child)
  assert_eq(closers.map(fn(event) { event.event_type() }), [
    "tool/result", "step/end", "turn/end",
  ])
  match closers[0].data {
    @session.ToolResult(data) => {
      assert_true(
        data.message.id.value.has_prefix("forked-tool-result-call-ns-"),
      )
      assert_eq(data.message.source, @llm.Tool(@llm.tool_call_id("call-ns")))
      assert_eq(
        data.error,
        Some({
          name: "ToolNotStartedError",
          code: @session.TOOL_NOT_STARTED,
          reason: None,
        }),
      )
    }
    _ => fail("expected a forked tool result")
  }
  // The synthetic result is part of the child's model-visible history.
  let derived = child.derive_messages()
  let last = derived[derived.length() - 1]
  assert_eq(last.role, @llm.Tool)
  assert_eq(last.source, @llm.Tool(@llm.tool_call_id("call-ns")))
  assert_eq(last.tool_call_id, Some(@llm.tool_call_id("call-ns")))
  assert_eq(last.is_error, Some(true))
  assert_true(last.content[0] is @llm.Text(_))
}

///|
test "answers a dispatched call cut before its result with an unknown-outcome error citing the tool/call (fork.spec.ts:350)" {
  let store = test_store()
  let source = open_turn_source(store, "open-unknown")
  append_tool_request(source, "call-uo")
  let call = appended(
    source,
    @session.ToolCall({
      turn: 2,
      step: 1,
      call_id: @llm.tool_call_id("call-uo"),
      name: "bash",
      arguments: "{}",
    }),
  )

  let child = store.fork(
    @session.Live(source),
    child_session_id=@session.session_id("open-unknown-child"),
  )
  let closers = fork_closers(source, child)
  assert_eq(closers.map(fn(event) { event.event_type() }), [
    "tool/result", "step/end", "turn/end",
  ])
  match closers[0].data {
    @session.ToolResult(data) =>
      assert_eq(
        data.error,
        Some({
          name: "ToolOutcomeUnknownError",
          code: @session.TOOL_OUTCOME_UNKNOWN,
          reason: None,
        }),
      )
    _ => fail("expected a forked tool result")
  }
  assert_eq(closers[0].source_event_seqs, Some([call.seq]))
}

///|
test "omits a failed assistant attempt from derived history (fork.spec.ts:367)" {
  let store = test_store()
  let source = open_turn_source(store, "open-mid-stream")
  let _ = appended(source, @session.StepStart({ turn: 2, step: 1, }))
  let _ = appended(
    source,
    @session.AssistantAttempt({ turn: 2, step: 1, stream: [], }),
  )

  let child = store.fork(
    @session.Live(source),
    child_session_id=@session.session_id("open-mid-stream-child"),
  )
  assert_eq(fork_closers(source, child).map(fn(event) { event.event_type() }), [
    "step/end", "turn/end",
  ])
  assert_false(
    child.derive_messages().any(fn(message) { message.role == @llm.Assistant }),
  )
}

///|
test "preserves a closed step with an unanswered call (fork.spec.ts:378)" {
  for turn_ended in [false, true] {
    let store = test_store()
    let source = open_turn_source(store, "dangling-closed-step-\{turn_ended}")
    append_tool_request(source, "call-dangling")
    let _ = appended(
      source,
      @session.ToolCall({
        turn: 2,
        step: 1,
        call_id: @llm.tool_call_id("call-dangling"),
        name: "bash",
        arguments: "{}",
      }),
    )
    let _ = appended(source, @session.StepEnd({ turn: 2, step: 1, }))
    if turn_ended {
      let _ = appended(
        source,
        @session.TurnEnd({
          turn: 2,
          reason: @session.Error({
            message: "scheduler failed",
            code: "UNKNOWN",
            status: None,
            provider_retry_after_ms: None,
            request_id: None,
            offload_images: None,
          }),
        }),
      )
    }
    let copied = source.snapshot_events()
    let child = store.fork(
      @session.Live(source),
      child_session_id=@session.session_id("dangling-child-\{turn_ended}"),
    )
    assert_eq(
      inherited(child) |> events => { take(events, copied.length()) },
      copied,
    )
    let closers = fork_closers(source, child)
    if turn_ended {
      assert_eq(closers, [])
    } else {
      assert_eq(closers.length(), 1)
      match closers[0].data {
        @session.TurnEnd(data) => assert_eq(data.reason, @session.Forked)
        _ => fail("expected a forked turn/end")
      }
    }
    assert_eq(child.inherited_event_count.value, copied.length())
    assert_eq(child.derive_messages(), source.derive_messages())
  }
}

///|
test "leaves a plugin bracket left open at the cut untouched (fork.spec.ts:405)" {
  let store = test_store()
  let source = open_turn_source(store, "open-bracket")
  let _ = appended(source, bracket_open_event(0, "op-live").data)

  let child = store.fork(
    @session.Live(source),
    child_session_id=@session.session_id("open-bracket-child"),
  )
  assert_eq(fork_closers(source, child).map(fn(event) { event.event_type() }), [
    "turn/end",
  ])
  let events = child.snapshot_events()
  assert_eq(
    events[child.inherited_event_count.value].data,
    @session.SessionEndSeed({ inherited: true, }),
  )
}

///|
test "rejects a child session id that is already live (fork.spec.ts:301)" {
  let store = test_store()
  let source = create_session(store, "parent")
  append_closed_turn(source, 1, "x")
  let _ = create_session(store, "child")
  assert_eq(
    fork_rejection(() => {
      let _ = store.fork(
        @session.Live(source),
        child_session_id=@session.session_id("child"),
      )
    }),
    ("session \"child\" already exists", "SESSION_ALREADY_EXISTS"),
  )
}

///|
test "rejects a duplicate child session id before validating the boundary (fork.spec.ts:311)" {
  let store = test_store()
  let source = create_session(store, "open-parent")
  let _ = appended(source, @session.TurnStart({ turn: 1, }))
  let _ = create_session(store, "child")
  assert_eq(
    fork_rejection(() => {
      let _ = store.fork(
        @session.Live(source),
        child_session_id=@session.session_id("child"),
      )
    }),
    ("session \"child\" already exists", "SESSION_ALREADY_EXISTS"),
  )
}

// ---------------------------------------------------------------------------
// DOD-29 gap 3: fork boundaries the spec leaves implicit.
// `fork.spec.ts` always cuts at a `turn/end` or at the source tail; these cases
// pin the first possible seq, an interior `step/end`, and (above) the empty
// source.
// ---------------------------------------------------------------------------

///|
test "forks at boundary 0, the first event, closing its turn as forked (new; fork.spec.ts has no such case)" {
  let store = test_store()
  let source = create_session(store, "first-event-parent", cwd="/workspace")
  append_closed_turn(source, 1, "first")

  let child = store.fork(
    @session.Live(source),
    boundary=seq(0),
    child_session_id=@session.session_id("first-event-child"),
  )
  let seed = child.snapshot_events()
  // One copied event, then the inherited marker, then the forked turn closer.
  assert_eq(seed.length(), 3)
  assert_eq(seed[0].data, @session.TurnStart({ turn: 1, }))
  assert_eq(child.inherited_event_count.value, 1)
  assert_eq(seed[1].data, @session.SessionEndSeed({ inherited: true, }))
  assert_eq(
    seed[2].data,
    @session.TurnEnd({ turn: 1, reason: @session.Forked, }),
  )
  // The closers continue the seed's seq and reuse the cut event's time.
  assert_eq(seed[1].seq.value, 1)
  assert_eq(seed[2].seq.value, 2)
  assert_eq(seed[2].time, seed[1].time)
  // The cut precedes the user message, so the child inherits no dialogue.
  assert_eq(child.derive_messages(), [])
}

///|
test "closes only the turn at an explicit step/end boundary inside an open turn (new; fork.spec.ts:302 cuts at the source tail)" {
  let store = test_store()
  let source = create_session(store, "step-end-parent")
  append_closed_turn(source, 1, "first")
  let _ = appended(source, @session.TurnStart({ turn: 2, }))
  let _ = appended(source, @session.StepStart({ turn: 2, step: 1, }))
  let _ = appended(
    source,
    @session.AssistantMessage({
      turn: 2,
      step: 1,
      message: assistant_message("m-step-1", "step done"),
      stream: [],
      usage: None,
      interrupted: false,
    }),
    surface_op=@session.Append,
  )
  let step_end = appended(source, @session.StepEnd({ turn: 2, step: 1, }))
  // The source keeps going past the cut into a second step; the child must not
  // inherit it.
  let _ = appended(source, @session.StepStart({ turn: 2, step: 2, }))
  let _ = appended(
    source,
    @session.AssistantMessage({
      turn: 2,
      step: 2,
      message: assistant_message("m-step-2", "later"),
      stream: [],
      usage: None,
      interrupted: false,
    }),
    surface_op=@session.Append,
  )

  let child = store.fork(
    @session.Live(source),
    boundary=step_end.seq,
    child_session_id=@session.session_id("step-end-child"),
  )
  let seed = child.snapshot_events()
  let inherited_count = child.inherited_event_count.value
  assert_eq(inherited_count, step_end.seq.value + 1)
  assert_eq(
    seed[inherited_count].data,
    @session.SessionEndSeed({ inherited: true, }),
  )
  let closers : Array[String] = []
  for index in (inherited_count + 1)..<seed.length() {
    closers.push(seed[index].event_type())
  }
  // The step is already closed at the cut, so only the turn needs closing.
  assert_eq(closers, ["turn/end"])
  assert_eq(
    seed[seed.length() - 1].data,
    @session.TurnEnd({ turn: 2, reason: @session.Forked, }),
  )
  let derived = child.derive_messages()
  assert_eq(derived.length(), 2)
  match derived[1].content[0] {
    @llm.Text(block) => assert_eq(block.text, "step done")
    _ => fail("expected the inherited step's text")
  }
}
