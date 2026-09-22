// Blackbox tests for the derived-message cache contract against a scratch
// oracle: project new nodes once, rebuild on surface replacements, return
// fresh arrays over shared messages, and remain value-equal to replay at every
// step.
// Behavior cases mirror `packages/core/session/tests/derived-cache.spec.ts`.
//
// Deviation: the spec's `Object.isFrozen(message)` assertions have no
// counterpart (see `session.mbt`'s file header). What survives is the shared
// identity the spec also pins — a message derived twice is the SAME value, and
// a fresh array holds the same messages a held array does.

///|
/// From-scratch oracle: replay the log into a fresh session and derive.
/// Source: `derived-cache.spec.ts:18` `scratch`.
fn scratch(
  session : @session.Session,
) -> Array[@llm.Message] raise @session.SessionError {
  seeded_session(
    "\{session.id().value}-scratch-\{session.seq().value}",
    session.snapshot_events(),
  ).derive_messages()
}

///|
test "stays deep-equal to a from-scratch replay derivation as the log grows (derived-cache.spec.ts:23)" {
  let session = detached_session("cache-grow")
  let _ = appended(session, @session.TurnStart({ turn: 1, }))
  let _ = append_user(session, "u1", "one")
  assert_eq(session.derive_messages(), scratch(session))

  let _ = append_user(session, "u2", "two")
  let _ = appended(
    session,
    @session.AssistantMessage({
      turn: 1,
      step: 1,
      message: assistant_message("a1", "reply"),
      stream: [],
      usage: None,
      interrupted: false,
    }),
    surface_op=@session.Append,
  )
  assert_eq(session.derive_messages(), scratch(session))

  // An empty-content assistant message hosts usage only and must not enter the
  // transcript, while still being a surface node.
  let _ = appended(
    session,
    @session.AssistantMessage({
      turn: 1,
      step: 2,
      message: @llm.create_assistant_message(
        id=@llm.message_id("a2"),
        content=[],
        provider="mock",
        model="mock",
      ),
      stream: [],
      usage: Some({
        input_tokens: 1,
        output_tokens: 0,
        total_tokens: None,
        cache_read_tokens: None,
        cache_write_tokens: None,
        reasoning_tokens: None,
      }),
      interrupted: false,
    }),
    surface_op=@session.Append,
  )
  assert_eq(session.derive_messages(), scratch(session))
  assert_eq(roles(session.derive_messages()), [
    @llm.User,
    @llm.User,
    @llm.Assistant,
  ])
}

///|
test "rebuilds on a surface replace and still matches scratch (derived-cache.spec.ts:58)" {
  let session = detached_session("cache-replace")
  let _ = appended(session, @session.TurnStart({ turn: 1, }))
  let _ = append_user(session, "u1", "one")
  let _ = append_user(session, "u2", "two")
  let before_replace = session.derive_messages()
  assert_eq(before_replace.length(), 2)

  let nodes = manager_nodes(session.surface())
  let _ = appended(
    session,
    @session.UserMessage(plugin_message("summary", "summary", "compact")),
    surface_op=@session.Replace(nodes[0], nodes[1]),
    source_event_seqs=[nodes[0], nodes[1]],
  )

  assert_eq(session.derive_messages().length(), 1)
  assert_eq(session.derive_messages(), scratch(session))
  // The array the caller already holds is untouched by the rebuild.
  assert_eq(before_replace.length(), 2)
}

///|
test "returns a fresh array per call: later appends never grow a held snapshot (derived-cache.spec.ts:76)" {
  let session = detached_session("cache-snapshot")
  let _ = appended(session, @session.TurnStart({ turn: 1, }))
  let _ = append_user(session, "u1", "one")
  let first = session.derive_messages()
  let _ = append_user(session, "u2", "two")
  let second = session.derive_messages()
  assert_eq(first.length(), 1)
  assert_eq(second.length(), 2)
  // Both arrays share the same message values.
  assert_eq(second[0], first[0])
}

///|
test "projects one appended event exactly as the full derivation projects its node (derived-cache.spec.ts:93)" {
  let session = detached_session("per-event")
  let _ = appended(session, @session.TurnStart({ turn: 1, }))
  let event = append_user(session, "u1", "hi")
  // Full and per-event derivation share one projection.
  let messages = session.derive_messages()
  assert_eq(
    session.derive_event_message(event),
    Some(messages[messages.length() - 1]),
  )
}

///|
test "reuses the logged event's content rather than a per-call copy (derived-cache.spec.ts:103)" {
  let session = detached_session("per-event-clone")
  let _ = appended(session, @session.TurnStart({ turn: 1, }))
  let event = append_user(session, "u1", "orig")

  let message = match session.derive_event_message(event) {
    Some(message) => message
    None => fail("expected the user/message to derive a message")
  }
  assert_eq(message.content, [text("orig")])
  // No copy: the projection hands back the logged message's own content array.
  let logged = match event.data {
    @session.UserMessage(logged) => logged.content
    _ => fail("expected a user/message event")
  }
  assert_true(physical_equal(message.content, logged))
  let messages = session.derive_messages()
  assert_eq(messages[messages.length() - 1].content, [text("orig")])
}

///|
test "projects no message for events that produce none (derived-cache.spec.ts:117)" {
  let session = detached_session("per-event-null")
  let _ = appended(session, @session.TurnStart({ turn: 1, }))
  let boundary = appended(session, @session.StepStart({ turn: 1, step: 1, }))
  assert_eq(session.derive_event_message(boundary), None)

  let empty = appended(
    session,
    @session.AssistantMessage({
      turn: 1,
      step: 1,
      message: @llm.create_assistant_message(
        id=@llm.message_id("a1"),
        content=[],
        provider="mock",
        model="mock",
      ),
      stream: [],
      usage: None,
      interrupted: false,
    }),
    surface_op=@session.Append,
  )
  assert_eq(session.derive_event_message(empty), None)
}
