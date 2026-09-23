// Blackbox tests for plugin-owned message projections.
// Behavior cases mirror `packages/core/session/tests/message-projections.spec.ts`.
//
// The spec augments `SessionEventMap` with a typed `test/project` payload; a
// MoonBit enum cannot be extended from another package, so the type arrives as
// `SessionEventData::Extension` and the definition decodes its own opaque
// payload. That is the same contract the TS runtime has — a plugin owns the
// shape of the events it declares — with the decoding moved into the plugin.

///|
/// The spec's `test/project` definition: rewrite the content of the message the
/// event cites, or reject the decision.
struct TestProjection {}

///|
impl @session.SessionMessageProjection for TestProjection with fn event_type(
  _self,
) {
  "test/project"
}

///|
impl @session.SessionMessageProjection for TestProjection with fn project(
  _self,
  event,
  context,
) {
  let payload = match event.data {
    @session.Extension(_, value) => value
    _ => return Err("test/project must carry an extension payload")
  }
  let cited = match payload {
    Object(fields) =>
      match fields.get("seq") {
        Some(Number(number, ..)) => number.to_int()
        _ => return Err("test/project requires a numeric seq")
      }
    _ => return Err("test/project payload must be an object")
  }
  let replacement = match payload {
    Object(fields) =>
      match fields.get("text") {
        Some(String(text)) => text
        _ => return Err("test/project requires a string text")
      }
    _ => return Err("test/project payload must be an object")
  }
  let index = cited - context.base_seq.value
  if index < 0 || index >= context.events.length() {
    return Err("test/project cites an event outside the supplied window")
  }
  let source = context.events[index]
  let original = match
    @session.derive_event_message(source, projected_messages=context.messages) {
    Some(message) => message
    None => return Err("test/project cites an event that derives to no message")
  }
  if replacement == "reject" {
    return Err("rejected decision")
  }
  let rewritten : @llm.Message = {
    ..original,
    content: [@llm.Text({ text: replacement, })],
  }
  let messages : Map[@session.SessionSeq, @llm.Message] = Map([])
  messages[source.seq] = rewritten
  Ok(messages)
}

///|
/// One `test/project` event citing `cited` and carrying its replacement text.
fn project_event(
  at : Int,
  cited : Int,
  value : String,
) -> @session.SessionEvent {
  event(
    at,
    @session.Extension(
      "test/project",
      Json::object({
        "seq": Json::number(cited.to_double()),
        "text": Json::string(value),
      }),
    ),
  )
}

///|
/// A mutable definition list, the shape the spec uses to unregister by
/// emptying the array the manager borrows.
fn projection_list() -> Array[&@session.SessionMessageProjection] {
  let definitions : Array[&@session.SessionMessageProjection] = [
    TestProjection::{ },
  ]
  definitions
}

///|
test "refuses required events when no interpreter is supplied (message-projections.spec.ts:36)" {
  let required = event(0, @session.Extension("image/offload", Json::object({})))
  assert_true(
    fold_rejection([required]).contains("requires a message projection"),
  )
  let surface = @session.SurfaceManager::new([required])
  assert_true(
    manager_rejection(fn() { read_nodes(surface) }).contains(
      "requires a message projection",
    ),
  )
}

///|
test "applies generic decisions atomically and replays them through detached folds (message-projections.spec.ts:46)" {
  let definitions = projection_list()
  let events : Array[@session.SessionEvent] = [user_event(0)]
  let original = folded(events, projections=definitions)
  assert_eq(fold_messages(events, original)[0].content, [text("u0")])

  // A rejected decision leaves the committed history untouched.
  let rejected = [user_event(0), project_event(1, 0, "reject")]
  assert_eq(projected_rejection(rejected, definitions), "rejected decision")
  assert_eq(
    fold_messages(events, folded(events, projections=definitions)),
    fold_messages(events, original),
  )

  // An accepted decision rewrites the message the event cites.
  let accepted = [user_event(0), project_event(1, 0, "projected")]
  let result = folded(accepted, projections=definitions)
  let messages = fold_messages(accepted, result)
  assert_eq(messages[0].content, [text("projected")])
  // The cited event keeps its own durable content.
  assert_eq(accepted[0].data, @session.UserMessage(user_message("m0", "u0")))
  // A projection changes content, never surface position.
  assert_eq(result.nodes, seqs([0]))

  let surface = @session.SurfaceManager::new(accepted, projections=definitions)
  assert_eq(manager_replace_generation(surface), 0)
  assert_eq(manager_content_generation(surface), 1)
  assert_eq(manager_messages(surface, accepted)[0].content, [text("projected")])
}

///|
test "refuses cached or pending decisions after the definition is removed (message-projections.spec.ts:62)" {
  let definitions = projection_list()
  let events = [user_event(0), project_event(1, 0, "changed")]
  let surface = @session.SurfaceManager::new(events, projections=definitions)
  assert_eq(manager_content_generation(surface), 1)
  assert_eq(manager_messages(surface, events)[0].content, [text("changed")])

  // A definition removed from the live list invalidates every cached read,
  // because the cached messages cannot outlive the interpreter that made them.
  definitions.pop() |> ignore
  let removed = "was removed or replaced"
  assert_true(manager_rejection(fn() { read_nodes(surface) }).contains(removed))
  assert_true(
    manager_rejection(fn() {
      match surface.content_generation() {
        Ok(_) => Ok(())
        Err(error) => Err(error)
      }
    }).contains(removed),
  )
  assert_true(
    manager_rejection(fn() {
      match surface.derive_event_message(events[0]) {
        Ok(_) => Ok(())
        Err(error) => Err(error)
      }
    }).contains(removed),
  )
  assert_true(
    manager_rejection(fn() {
      match surface.replace_generation() {
        Ok(_) => Ok(())
        Err(error) => Err(error)
      }
    }).contains(removed),
  )
}

///|
test "applies a supplied interpreter to a loaded window with absolute sequences (message-projections.spec.ts:97)" {
  let definitions = projection_list()
  let events = [user_event(0), user_event(1), project_event(2, 1, "window")]
  // The window starts at absolute seq 1, so the cited source is at window
  // index 0 rather than at its absolute position.
  let window_events = [events[1], events[2]]
  let surface = @session.SurfaceManager::new(
    window_events,
    base_seq=offset(1),
    projections=definitions,
  )
  assert_eq(manager_nodes(surface), seqs([1]))
  match surface.derive_event_message(events[1]) {
    Ok(Some(message)) => assert_eq(message.content, [text("window")])
    Ok(None) => fail("expected the cited message to be projected")
    Err(error) => {
      println("unexpected projection rejection: \{error.message()}")
      panic()
    }
  }
}

///|
test "does not retain an interpreter for a candidate that never committed (message-projections.spec.ts:108)" {
  let definitions = projection_list()
  let events : Array[@session.SessionEvent] = [user_event(0)]
  let surface = @session.SurfaceManager::new(events, projections=definitions)
  match surface.validate_next(project_event(1, 0, "unused")) {
    Ok(_) => ()
    Err(error) => {
      println("unexpected candidate rejection: \{error.message()}")
      panic()
    }
  }
  // The candidate never entered the log, so nothing was retained for it and the
  // read still succeeds once the definition is gone.
  definitions.pop() |> ignore
  match surface.derive_event_message(events[0]) {
    Ok(Some(message)) => assert_eq(message.content, [text("u0")])
    Ok(None) => fail("expected the original message")
    Err(error) => {
      println("unexpected projection rejection: \{error.message()}")
      panic()
    }
  }
}

///|
test "returns a projected-message map the caller owns (message-projections.spec.ts:46)" {
  let definitions = projection_list()
  let events = [user_event(0), project_event(1, 0, "projected")]
  let first = folded(events, projections=definitions)
  assert_eq(fold_messages(events, first)[0].content, [text("projected")])
  // The returned map is the fold's own, not a view of any caller's input.
  // Corrupting it cannot reach a later fold — which is the detachedness the
  // hand-off note in `surface.mbt` claims.
  first.projected_messages[seq(0)] = user_message("m0", "corrupted")
  let second = folded(events, projections=definitions)
  assert_eq(fold_messages(events, second)[0].content, [text("projected")])
}

///|
test "commits a validated projection candidate once the exact event lands (message-projections.spec.ts:97)" {
  let definitions = projection_list()
  let events : Array[@session.SessionEvent] = [user_event(0)]
  let surface = @session.SurfaceManager::new(events, projections=definitions)
  assert_eq(manager_content_generation(surface), 0)
  let candidate = project_event(1, 0, "pending")
  match surface.validate_next(candidate) {
    Ok(_) => ()
    Err(error) => fail("unexpected candidate rejection: \{error.message()}")
  }
  events.push(candidate)
  // The generation getter itself folds the pending delta, so it counts the
  // committed projection.
  assert_eq(manager_content_generation(surface), 1)
  assert_eq(manager_messages(surface, events)[0].content, [text("pending")])
}
