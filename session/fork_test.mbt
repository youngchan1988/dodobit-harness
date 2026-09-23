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
test "forks an empty live session as an empty child with lineage metadata (fork.spec.ts:61)" {
  let store = test_store()
  let _ = create_session(store, "empty-parent", cwd="/workspace")
  let child = store.fork(
    @session.Id(@session.session_id("empty-parent")),
    child_session_id=@session.session_id("empty-child"),
  )

  assert_eq(inherited(child), [])
  assert_eq(child.header.id, @session.session_id("empty-child"))
  assert_eq(child.header.cwd, Some("/workspace"))
  assert_eq(
    child.header.parent_session,
    Some(@session.session_id("empty-parent")),
  )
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
  assert_eq(child.header.parent_session, Some(@session.session_id("parent")))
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
  assert_eq(child.first_live_seq.value, open.seq.value + 1)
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
test "rejects selected slices whose boundary is inside an open turn (fork.spec.ts:234)" {
  let store = test_store()
  // Each builder leaves the log at an open-turn position; the boundary is that
  // position.
  let builders : Array[
    (String, (@session.Session) -> Unit raise @session.SessionError),
  ] = [
    (
      "turn/start",
      session => {
        let _ = appended(session, @session.TurnStart({ turn: 1, }))
      },
    ),
    (
      "step/start",
      session => {
        let _ = appended(session, @session.TurnStart({ turn: 1, }))
        let _ = appended(session, @session.StepStart({ turn: 1, step: 1, }))
      },
    ),
    (
      "user/message",
      session => {
        let _ = appended(session, @session.TurnStart({ turn: 1, }))
        let _ = appended(
          session,
          @session.UserMessage(user_message("m", "open")),
          surface_op=@session.Append,
        )
      },
    ),
    (
      "assistant/message",
      session => {
        let _ = appended(session, @session.TurnStart({ turn: 1, }))
        let _ = appended(session, @session.StepStart({ turn: 1, step: 1, }))
        let _ = appended(
          session,
          @session.AssistantMessage({
            turn: 1,
            step: 1,
            message: assistant_message("m", "partial"),
            stream: [],
            usage: None,
            interrupted: false,
          }),
          surface_op=@session.Append,
        )
      },
    ),
    (
      "tool/call",
      session => {
        let _ = appended(session, @session.TurnStart({ turn: 1, }))
        let _ = appended(session, @session.StepStart({ turn: 1, step: 1, }))
        let _ = appended(
          session,
          @session.AssistantMessage({
            turn: 1,
            step: 1,
            message: @llm.create_assistant_message(
              id=@llm.message_id("m"),
              content=[
                @llm.ToolCall({
                  id: @llm.tool_call_id("call-open"),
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
        let _ = appended(session, tool_call_at(4, 1, 1, "call-open", 0L).data)
      },
    ),
  ]

  for entry in builders {
    let last_type = entry.0
    let build = entry.1
    let source = create_session(store, "open-\{last_type}")
    build(source)
    let boundary = last_seq(source)
    assert_eq(
      fork_rejection(() => {
        let _ = store.fork(@session.Live(source), boundary~)
      }),
      (
        "fork boundary \{boundary.value} in session \"open-\{last_type}\" ends inside open turn 1",
        "OPEN_TURN",
      ),
    )
  }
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
