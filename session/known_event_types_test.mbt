// Blackbox tests for the generated session event vocabulary.
// `known-event-types.ts` is GENERATED upstream and has no spec of its own, so
// these cases assert the properties its doc comments state, and pin the emitted
// order and length so a regeneration that drops or reorders an entry fails here.

///|
test "exposes the generated vocabulary in its emitted order (known-event-types.ts:22)" {
  let types = @session.known_session_event_types()
  assert_eq(types.length(), 65)
  assert_eq(types[0], "action-cards/decision")
  assert_eq(types[types.length() - 1], "workspace/changes")
}

///|
test "keeps the vocabulary wider than the modelled event payloads (known-event-types.ts:22)" {
  let types = @session.known_session_event_types()
  // Declared by this repository but modelled by another package: these arrive
  // as `Extension` yet still count as known, which is what makes the surface
  // validator reject metadata on them even when they are `ignorable`.
  assert_true(types.contains("session/title"))
  assert_true(types.contains("tool/ptc-dispatch"))
  assert_true(types.contains("compaction/start"))
  assert_true(types.contains("approval/asked"))
  // Every payload the port does model is a member too.
  assert_true(types.contains("turn/start"))
  assert_true(types.contains("turn/end"))
  assert_true(types.contains("step/start"))
  assert_true(types.contains("step/end"))
  assert_true(types.contains("user/message"))
  assert_true(types.contains("system/message"))
  assert_true(types.contains("assistant/message"))
  assert_true(types.contains("assistant/attempt"))
  assert_true(types.contains("tool/call"))
  assert_true(types.contains("tool/result"))
  assert_true(types.contains("request/header"))
  assert_true(types.contains("request/context"))
  assert_true(types.contains("session/end-seed"))
}

///|
test "rejects an event type outside the vocabulary (known-event-types.ts:22)" {
  assert_true(@session.is_known_session_event_type("turn/start"))
  assert_false(@session.is_known_session_event_type("test/project"))
  assert_false(@session.is_known_session_event_type(""))
}

///|
test "marks only image/offload as needing a message projection (known-event-types.ts:84)" {
  assert_eq(@session.message_projection_event_types(), ["image/offload"])
  assert_true(@session.requires_message_projection("image/offload"))
  assert_false(@session.requires_message_projection("user/message"))
  assert_false(@session.requires_message_projection("test/project"))
}

///|
test "hands out copies so a caller cannot mutate the vocabulary (known-event-types.ts:22)" {
  let types = @session.known_session_event_types()
  let count = types.length()
  for _ in 0..<count {
    types.pop() |> ignore
  }
  assert_eq(types.length(), 0)
  assert_eq(@session.known_session_event_types().length(), 65)
  let projections = @session.message_projection_event_types()
  projections.pop() |> ignore
  assert_eq(@session.message_projection_event_types(), ["image/offload"])
}
