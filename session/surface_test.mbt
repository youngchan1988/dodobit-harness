// Blackbox tests for the session surface layer.
// Behavior cases mirror `packages/core/session/tests/surface.spec.ts`.

///|
/// A surface-eligible event carrying no marker at all, the shape a seed or a
/// load record has before validation.
fn markerless_user_event() -> @session.SessionEvent {
  {
    seq: seq(0),
    time: 1,
    data: @session.UserMessage(user_message("m0", "hidden")),
    ignorable: false,
    surface_op: None,
    source_event_seqs: None,
  }
}

///|
/// One manager read reduced to `Result[Unit, _]`, for `manager_rejection`.
fn read_nodes(
  surface : @session.SurfaceManager,
) -> Result[Unit, @session.SessionSurfaceError] {
  match surface.nodes() {
    Ok(_) => Ok(())
    Err(error) => Err(error)
  }
}

// ---------------------------------------------------------------------------
// foldSurface source-event references

///|
test "accepts absent or valid source-event references and complete replacement coverage (surface.spec.ts:105)" {
  let events = [
    user_event(0),
    user_event(1),
    replacement_event(2, "summary", op=replace(0, 1), source_event_seqs=[0, 1]),
  ]
  assert_eq(folded(events).nodes, seqs([2]))
}

///|
test "rejects source-event references on a non-surface event (surface.spec.ts:117)" {
  let event : @session.SessionEvent = {
    seq: seq(0),
    time: 1,
    data: @session.TurnStart({ turn: 1, }),
    ignorable: false,
    surface_op: None,
    source_event_seqs: Some([seq(0)]),
  }
  assert_true(fold_rejection([event]).contains("cannot carry sourceEventSeqs"))
}

///|
test "rejects obsolete assistant source-event references (surface.spec.ts:128)" {
  let event = assistant_event(0, "", source_event_seqs=[])
  assert_true(fold_rejection([event]).contains("embeds its source stream"))
}

///|
test "rejects an empty source-event array (surface.spec.ts:152)" {
  let events = [user_event(0, source_event_seqs=[])]
  assert_true(fold_rejection(events).contains("must not be empty"))
}

///|
test "rejects duplicate source-event references (surface.spec.ts:155)" {
  let events = [user_event(0), user_event(1, source_event_seqs=[0, 0])]
  assert_true(fold_rejection(events).contains("must not contain duplicates"))
}

///|
test "rejects a self-referencing source event (surface.spec.ts:160)" {
  let events = [user_event(0, source_event_seqs=[0])]
  assert_true(fold_rejection(events).contains("must reference earlier events"))
}

///|
test "rejects a non-contiguous event sequence (surface.spec.ts:161)" {
  let events = [user_event(0), user_event(2, source_event_seqs=[1])]
  assert_true(
    fold_rejection(events).contains("seq 2 is not contiguous; expected 1"),
  )
}

///|
test "rejects incomplete replacement coverage (surface.spec.ts:162)" {
  let events = [
    user_event(0),
    user_event(1),
    replacement_event(2, "x", op=replace(0, 1), source_event_seqs=[0]),
  ]
  assert_true(fold_rejection(events).contains("missing 1"))
}

// ---------------------------------------------------------------------------
// foldSurface tool-result rewrites

///|
test "rejects a tool-result replacement spanning multiple current nodes (surface.spec.ts:176)" {
  let events = [
    user_event(0),
    user_event(1),
    tool_result_event(2, "rewrite", "r", op=replace(0, 1), source_event_seqs=[
      0, 1,
    ]),
  ]
  assert_true(
    fold_rejection(events).contains("must rewrite exactly one current node"),
  )
}

///|
test "rejects a tool-result replacement targeting a non-result node (surface.spec.ts:185)" {
  let events = [
    user_event(0),
    tool_result_event(1, "rewrite", "r", op=replace(0, 0), source_event_seqs=[0]),
  ]
  assert_true(
    fold_rejection(events).contains("must target a current tool/result"),
  )
}

///|
test "rejects tool-result changes outside the content (surface.spec.ts:193)" {
  let events = [
    tool_result_event(0, "original", "original"),
    tool_result_event(1, "changed", "changed", op=replace(0, 0), source_event_seqs=[
      0,
    ]),
  ]
  assert_true(fold_rejection(events).contains("may change only content"))
}

///|
test "rejects a replacement that flips the result block failure flag (surface.spec.ts:201)" {
  let events = [
    tool_result_event(0, "original", "same"),
    tool_result_event(
      1,
      "original",
      "same",
      op=replace(0, 0),
      source_event_seqs=[0],
      is_error=true,
    ),
  ]
  assert_true(fold_rejection(events).contains("may change only content"))
}

///|
test "accepts a replacement that changes only the result content (surface.spec.ts:193)" {
  // The message identity must survive, which is what the explicit id supplies.
  let events = [
    tool_result_event(0, "call", "before"),
    tool_result_event(
      1,
      "call",
      "after",
      op=replace(0, 0),
      source_event_seqs=[0],
      id="m0",
    ),
  ]
  assert_eq(folded(events).nodes, seqs([1]))
}

///|
test "compares tool-result rest fields structurally (surface.spec.ts:225)" {
  let tags = fn(value : String) -> Json {
    Json::object({ "tags": Json::array([Json::string(value)]) })
  }
  let nested = Json::object({
    "tags": Json::array([
      Json::string("a"),
      Json::object({ "n": Json::number(1.0) }),
    ]),
  })
  let same_shape = Json::object({
    "tags": Json::array([
      Json::string("a"),
      Json::object({ "n": Json::number(1.0) }),
    ]),
  })
  // Structurally equal payloads (fresh values) pass the rest-field comparison.
  let accepted = folded([
    tool_result_event(0, "c-meta", "r", meta=nested),
    tool_result_event(
      1,
      "c-meta",
      "r",
      op=replace(0, 0),
      source_event_seqs=[0],
      id="m0",
      meta=same_shape,
    ),
  ])
  assert_eq(accepted.nodes, seqs([1]))
  // Same length, drifted element.
  assert_true(
    fold_rejection([
      tool_result_event(0, "c-meta", "r", meta=tags("a")),
      tool_result_event(
        1,
        "c-meta",
        "r",
        op=replace(0, 0),
        source_event_seqs=[0],
        id="m0",
        meta=tags("b"),
      ),
    ]).contains("may change only content"),
  )
  // Array against a non-array on one side.
  assert_true(
    fold_rejection([
      tool_result_event(0, "c-meta", "r", meta=tags("a")),
      tool_result_event(
        1,
        "c-meta",
        "r",
        op=replace(0, 0),
        source_event_seqs=[0],
        id="m0",
        meta=Json::object({ "tags": Json::string("a") }),
      ),
    ]).contains("may change only content"),
  )
  // Same key count, different key names.
  assert_true(
    fold_rejection([
      tool_result_event(
        0,
        "c-meta",
        "r",
        meta=Json::object({ "left": Json::number(1.0) }),
      ),
      tool_result_event(
        1,
        "c-meta",
        "r",
        op=replace(0, 0),
        source_event_seqs=[0],
        id="m0",
        meta=Json::object({ "right": Json::number(1.0) }),
      ),
    ]).contains("may change only content"),
  )
  // Different key counts.
  assert_true(
    fold_rejection([
      tool_result_event(
        0,
        "c-meta",
        "r",
        meta=Json::object({ "one": Json::number(1.0) }),
      ),
      tool_result_event(
        1,
        "c-meta",
        "r",
        op=replace(0, 0),
        source_event_seqs=[0],
        id="m0",
        meta=Json::object({ "one": Json::number(1.0), "two": Json::number(2.0) }),
      ),
    ]).contains("may change only content"),
  )
}

// ---------------------------------------------------------------------------
// SurfaceManager

///|
test "folds a contiguous window without materializing earlier sequences (surface.spec.ts:267)" {
  let base = 400000
  let events = [
    user_event(base),
    user_event(base + 1),
    replacement_event(base + 2, "x", op=replace(base, base), source_event_seqs=[
      base,
    ]),
  ]
  let surface = @session.SurfaceManager::new(events, base_seq=offset(base))
  assert_eq(manager_nodes(surface), seqs([base + 2, base + 1]))
  assert_eq(manager_replace_generation(surface), 1)
}

///|
test "validates tool-result rewrites against a nonzero window offset (surface.spec.ts:283)" {
  let base = 400000
  let events = [
    tool_result_event(base, "call", "r"),
    tool_result_event(
      base + 1,
      "call",
      "r",
      op=replace(base, base),
      source_event_seqs=[base],
      id="m\{base}",
    ),
  ]
  let surface = @session.SurfaceManager::new(events, base_seq=offset(base))
  assert_eq(manager_nodes(surface), seqs([base + 1]))
}

///|
test "rejects a replacement that crosses a loaded window head (surface.spec.ts:300)" {
  let base = 400000
  let events = [
    user_event(base),
    replacement_event(base + 1, "x", op=replace(base - 1, base), source_event_seqs=[
      base - 1,
      base,
    ]),
  ]
  let surface = @session.SurfaceManager::new(events, base_seq=offset(base))
  let message = manager_rejection(fn() { read_nodes(surface) })
  assert_true(
    message.contains("surface replace: start seq 399999 not found in surface"),
  )
}

///|
test "shares ordered entries and nested replacement ranges with foldSurface (surface.spec.ts:314)" {
  let events = [
    user_event(0),
    user_event(1),
    replacement_event(2, "summary", op=replace(0, 0), source_event_seqs=[0]),
    replacement_event(3, "summary 2", op=replace(2, 1), source_event_seqs=[2, 1]),
  ]
  let surface = @session.SurfaceManager::new(events)
  let result = folded(events)
  assert_eq(result.nodes, manager_nodes(surface))
  assert_eq(result.replacements, [
    { seq: seq(2), start: seq(0), end: seq(0), shadowed_seqs: seqs([0]), },
    { seq: seq(3), start: seq(2), end: seq(1), shadowed_seqs: seqs([2, 1]), },
  ])
  // A caller mutating the fold's detached result cannot reach the surface or a
  // later fold.
  result.nodes[0] = seq(99)
  result.replacements[0].shadowed_seqs.push(seq(99))
  assert_eq(manager_nodes(surface), seqs([3]))
  assert_eq(folded(events).nodes, seqs([3]))
  assert_eq(folded(events).replacements[0].shadowed_seqs, seqs([0]))
}

///|
test "does not retain fold-only replacement history in incremental state (surface.spec.ts:344)" {
  let events = [
    user_event(0),
    replacement_event(1, "b", op=replace(0, 0), source_event_seqs=[0]),
  ]
  let surface = @session.SurfaceManager::new(events)
  assert_eq(manager_nodes(surface), seqs([1]))
  // The fold reports the replacement; the manager's state carries no
  // replacement list at all (TS asserts `Object.hasOwn(_state, 'replacements')`
  // is false, which the port expresses by not declaring the field).
  assert_eq(folded(events).replacements, [
    { seq: seq(1), start: seq(0), end: seq(0), shadowed_seqs: seqs([0]), },
  ])
}

///|
test "foldSurface reports the same invalid replacement failures as the manager (surface.spec.ts:362)" {
  let events = [
    user_event(0),
    turn_start_event(1),
    replacement_event(2, "x", op=replace(1, 0), source_event_seqs=[0]),
  ]
  assert_true(fold_rejection(events).contains("start seq 1 not found"))
  let surface = @session.SurfaceManager::new(events)
  assert_true(
    manager_rejection(fn() { read_nodes(surface) }).contains(
      "start seq 1 not found",
    ),
  )
}

///|
test "leaves incremental state unchanged when candidate validation fails (surface.spec.ts:383)" {
  let events : Array[@session.SessionEvent] = [user_event(0)]
  let surface = @session.SurfaceManager::new(events)
  let nodes = manager_nodes(surface)
  assert_eq(nodes, seqs([0]))
  assert_eq(manager_replace_generation(surface), 0)

  let candidate = assistant_event(1, "invalid", op=replace(0, 0))
  match surface.validate_next(candidate) {
    Ok(_) => fail("expected the candidate to be refused")
    Err(error) => assert_true(error.message().contains("missing 0"))
  }
  assert_eq(events.length(), 1)
  // The rejected candidate never enters the log, and the surface keeps the
  // array it already handed out.
  assert_true(physical_equal(manager_nodes(surface), nodes))
  assert_eq(nodes, seqs([0]))
  assert_eq(manager_replace_generation(surface), 0)

  events.push(user_event(1))
  assert_true(physical_equal(manager_nodes(surface), nodes))
  assert_eq(nodes, seqs([0, 1]))
  assert_eq(manager_replace_generation(surface), 0)
  assert_eq(folded(events).nodes, nodes)
}

///|
test "rejects a surface-eligible event without its mandatory marker (surface.spec.ts:426)" {
  assert_true(
    fold_rejection([markerless_user_event()]).contains(
      "surface-eligible and requires a surfaceOp marker",
    ),
  )
}

///|
test "rejects surfaceOp on a non-surface event (surface.spec.ts:440)" {
  let malformed : @session.SessionEvent = {
    ..turn_start_event(0),
    surface_op: Some(@session.Append),
  }
  assert_true(
    fold_rejection([malformed]).contains(
      "not surface-eligible and cannot carry surfaceOp",
    ),
  )
}

///|
test "folds an ordered sequence list from surfaceOp append markers (surface.spec.ts:453)" {
  let events = [
    turn_start_event(0),
    user_event(1),
    assistant_event(2, "hi"),
    turn_end_event(3),
  ]
  assert_eq(folded(events).nodes, seqs([1, 2]))
}

///|
test "empty surface yields empty nodes (surface.spec.ts:461)" {
  let events = [
    turn_start_event(0),
    event(1, @session.StepStart({ turn: 1, step: 1, })),
    event(2, @session.StepEnd({ turn: 1, step: 1, })),
    turn_end_event(3),
  ]
  let result = folded(events)
  assert_eq(result.nodes, seqs([]))
  let none : Array[@llm.Message] = []
  assert_eq(fold_messages(events, result), none)
}

///|
test "picks up new events incrementally (surface.spec.ts:471)" {
  let events : Array[@session.SessionEvent] = [
    turn_start_event(0),
    user_event(1),
    assistant_event(2, "hi"),
    turn_end_event(3),
  ]
  let surface = @session.SurfaceManager::new(events)
  assert_eq(manager_nodes(surface).length(), 2)
  events.push(tool_result_event(4, "c1", "ok"))
  let nodes = manager_nodes(surface)
  assert_eq(nodes.length(), 3)
  // Seq 4: after turn/end at seq 3.
  assert_eq(nodes[2], seq(4))
}

///|
test "replays identically from a seeded log with surface markers (surface.spec.ts:486)" {
  let events = [
    turn_start_event(0),
    user_event(1),
    assistant_event(2, "hi"),
    turn_end_event(3),
    tool_result_event(4, "c1", "ok"),
  ]
  let surface = @session.SurfaceManager::new(events)
  assert_eq(manager_nodes(surface), seqs([1, 2, 4]))
  assert_eq(
    manager_messages(surface, events),
    fold_messages(events, folded(events)),
  )
}

///|
test "rebuild with replace operation splices out shadowed nodes (surface.spec.ts:501)" {
  let events = [
    turn_start_event(0),
    user_event(1),
    assistant_event(2, "hi"),
    turn_end_event(3),
    replacement_event(4, "summary", op=replace(1, 2), source_event_seqs=[1, 2]),
  ]
  assert_eq(folded(events).nodes, seqs([4]))
}

///|
test "replace with both ends at real nodes splices only the range (surface.spec.ts:510)" {
  let events = [
    user_event(0),
    user_event(1),
    user_event(2),
    replacement_event(3, "summary", op=replace(0, 1), source_event_seqs=[0, 1]),
  ]
  assert_eq(folded(events).nodes, seqs([3, 2]))
}

///|
test "single-node replacement (surface.spec.ts:529)" {
  let events = [
    user_event(0),
    user_event(1),
    replacement_event(2, "x", op=replace(1, 1), source_event_seqs=[1]),
  ]
  assert_eq(folded(events).nodes, seqs([0, 2]))
}

///|
test "rejects a replacement whose start is not in the surface (surface.spec.ts:545)" {
  let events = [
    user_event(0),
    turn_start_event(1),
    replacement_event(2, "y", op=replace(1, 0), source_event_seqs=[0]),
  ]
  assert_true(
    fold_rejection(events).contains("surface replace: start seq 1 not found"),
  )
}

///|
test "rejects a replacement whose end is not in the surface (surface.spec.ts:557)" {
  let events = [
    user_event(0),
    turn_start_event(1),
    replacement_event(2, "y", op=replace(0, 1), source_event_seqs=[0]),
  ]
  assert_true(
    fold_rejection(events).contains("surface replace: end seq 1 not found"),
  )
}

///|
test "rejects a replacement whose start follows its end (surface.spec.ts:569)" {
  let events = [
    user_event(0),
    user_event(1),
    replacement_event(2, "y", op=replace(1, 0), source_event_seqs=[1, 0]),
  ]
  assert_true(fold_rejection(events).contains("is after end seq 0"))
}

///|
test "replace starting at a non-head position preserves surrounding order (surface.spec.ts:601)" {
  let events = [
    user_event(0),
    user_event(1),
    user_event(2),
    replacement_event(3, "x", op=replace(1, 1), source_event_seqs=[1]),
  ]
  assert_eq(folded(events).nodes, seqs([0, 3, 2]))
}

// ---------------------------------------------------------------------------
// deriveMessages with surface

///|
test "derives the surface messages in model-visible order (surface.spec.ts:638)" {
  let events = [
    turn_start_event(0),
    user_event(1),
    assistant_event(2, "hi"),
    turn_end_event(3),
  ]
  let messages = fold_messages(events, folded(events))
  assert_eq(messages.length(), 2)
  assert_eq(messages[0].role, @llm.Role::User)
  assert_eq(messages[0].content, [text("u1")])
  assert_eq(messages[1].role, @llm.Role::Assistant)
  assert_eq(messages[1].content, [text("hi")])
}

///|
test "surface path skips non-surface events such as attempts and boundaries (surface.spec.ts:648)" {
  let events = [
    turn_start_event(0),
    event(1, @session.AssistantAttempt({ turn: 1, step: 1, stream: [], })),
    user_event(2),
    assistant_event(3, "hi"),
    turn_end_event(4),
  ]
  assert_eq(fold_messages(events, folded(events)).length(), 2)
}

///|
test "respects replacement so shadowed nodes are excluded (surface.spec.ts:675)" {
  let events = [
    user_event(0),
    replacement_event(1, "compacted", op=replace(0, 0), source_event_seqs=[0]),
  ]
  let messages = fold_messages(events, folded(events))
  assert_eq(messages.length(), 1)
  assert_eq(messages[0].content, [text("compacted")])
}

///|
test "shows injected-context and user messages verbatim (surface.spec.ts:690)" {
  let events = [
    event(
      0,
      @session.UserMessage(plugin_message("m0", "file changed", "watcher")),
      op=@session.Append,
    ),
    user_event(1),
  ]
  let messages = fold_messages(events, folded(events))
  assert_eq(messages.length(), 2)
  assert_eq(messages[0].content, [text("file changed")])
  assert_eq(messages[1].content, [text("u1")])
}

///|
test "skips a surface node that derives to no message (surface.spec.ts:726)" {
  let events = [
    turn_start_event(0),
    event(1, @session.StepStart({ turn: 1, step: 1, })),
    event(
      2,
      @session.AssistantMessage({
        turn: 1,
        step: 1,
        message: @llm.create_assistant_message(
          id=@llm.message_id("m2"),
          content=[],
          provider="mock",
          model="mock",
        ),
        stream: [],
        usage: None,
        interrupted: false,
      }),
      op=@session.Append,
    ),
    event(3, @session.StepEnd({ turn: 1, step: 1, })),
    turn_end_event(4),
  ]
  let result = folded(events)
  // The empty assistant message is on the surface but projects to no message.
  assert_eq(result.nodes, seqs([2]))
  let none : Array[@llm.Message] = []
  assert_eq(fold_messages(events, result), none)
}

// ---------------------------------------------------------------------------
// surface type guards

///|
test "isSurfaceEligibleType is true only for message-producing types (surface.spec.ts:799)" {
  assert_true(@session.is_surface_eligible_type("system/message"))
  assert_true(@session.is_surface_eligible_type("user/message"))
  assert_true(@session.is_surface_eligible_type("assistant/message"))
  assert_true(@session.is_surface_eligible_type("tool/result"))
  assert_false(@session.is_surface_eligible_type("turn/start"))
  assert_false(@session.is_surface_eligible_type("assistant/attempt"))
}

///|
test "isSurfaceEvent narrows a fully-formed surface event (surface.spec.ts:807)" {
  assert_true(@session.is_surface_event(user_event(0)))
  assert_true(@session.is_surface_event(assistant_event(0, "hi")))
}

///|
test "isSurfaceEvent rejects a non-surface-eligible type (surface.spec.ts:813)" {
  assert_false(@session.is_surface_event(turn_start_event(0)))
}

///|
test "isSurfaceEvent rejects a surface-eligible type missing its marker (surface.spec.ts:819)" {
  let markerless = markerless_user_event()
  assert_true(@session.is_surface_eligible_type(markerless.event_type()))
  assert_false(@session.is_surface_event(markerless))
}

///|
test "splits surface events into append-origin and replacement by their marker (surface.spec.ts:833)" {
  let appended = user_event(1)
  let replacement = replacement_event(3, "checkpoint", op=replace(1, 2), source_event_seqs=[
    1, 2,
  ])
  assert_true(@session.is_append_surface_event(appended))
  assert_false(@session.is_replacement_surface_event(appended))
  assert_false(@session.is_append_surface_event(replacement))
  assert_true(@session.is_replacement_surface_event(replacement))
}

///|
test "rejects log-only and markerless events from both marker guards (surface.spec.ts:847)" {
  let boundary = turn_start_event(0)
  let markerless = markerless_user_event()
  assert_false(@session.is_append_surface_event(boundary))
  assert_false(@session.is_replacement_surface_event(boundary))
  assert_false(@session.is_append_surface_event(markerless))
  assert_false(@session.is_replacement_surface_event(markerless))
}

// ---------------------------------------------------------------------------
// SurfaceManager.replaceGeneration

///|
test "folds the pending log delta on access and counts replaces (surface.spec.ts:869)" {
  let events : Array[@session.SessionEvent] = [
    turn_start_event(0),
    user_event(1),
    user_event(2),
  ]
  let surface = @session.SurfaceManager::new(events)
  // Read the generation FIRST, so the getter itself folds the pending delta
  // rather than piggybacking on a nodes read.
  assert_eq(manager_replace_generation(surface), 0)
  let nodes = manager_nodes(surface)
  events.push(
    replacement_event(3, "summary", op=@session.Replace(nodes[0], nodes[1]), source_event_seqs=[
      1, 2,
    ]),
  )
  assert_eq(manager_replace_generation(surface), 1)
}

// ---------------------------------------------------------------------------
// system/message surface node

///|
test "projects a system node as the leading system message and an empty one as no message (surface.spec.ts:912)" {
  let events : Array[@session.SessionEvent] = [
    turn_start_event(0),
    event(1, @session.StepStart({ turn: 1, step: 1, })),
    system_event(2, "be brief"),
    user_event(3),
  ]
  let result = folded(events)
  let messages = fold_messages(events, result)
  assert_eq(messages.map(fn(message) { message.role }), [
    @llm.Role::System,
    @llm.Role::User,
  ])
  assert_eq(messages[0].content, [text("be brief")])

  // Rewriting the head with an empty rendering clears the system prompt while
  // keeping the node's surface position.
  let head = result.nodes[0]
  events.push(
    system_event(4, "", op=@session.Replace(head, head), source_event_seqs=[
      head.value,
    ]),
  )
  let cleared = folded(events)
  assert_eq(cleared.nodes, seqs([4, 3]))
  assert_eq(fold_messages(events, cleared).map(fn(message) { message.role }), [
    @llm.Role::User,
  ])
}

///|
test "replaces node 0 with a new system node and rejects other rewrites of the head (surface.spec.ts:930)" {
  let replaced = folded([
    system_event(0, "v1"),
    user_event(1),
    system_event(2, "v2", op=replace(0, 0), source_event_seqs=[0]),
  ])
  assert_eq(replaced.nodes, seqs([2, 1]))

  assert_true(
    fold_rejection([
      system_event(0, "v1"),
      user_event(1),
      user_event(2, op=replace(0, 1), source_event_seqs=[0, 1]),
    ]).contains("node 0 holds the system prompt"),
  )
  assert_true(
    fold_rejection([
      system_event(0, "v1"),
      user_event(1),
      system_event(2, "v2", op=replace(0, 1), source_event_seqs=[0, 1]),
    ]).contains("node 0 holds the system prompt"),
  )
}

///|
test "leaves later system nodes and a non-system head unprotected (surface.spec.ts:945)" {
  let later = folded([
    system_event(0, "v1"),
    user_event(1),
    system_event(2, "v2"),
    user_event(3),
    user_event(4, op=replace(1, 3), source_event_seqs=[1, 2, 3]),
  ])
  assert_eq(later.nodes, seqs([0, 4]))

  let plain_head = folded([
    user_event(0),
    user_event(1),
    user_event(2, op=replace(0, 1), source_event_seqs=[0, 1]),
  ])
  assert_eq(plain_head.nodes, seqs([2]))
}

// ---------------------------------------------------------------------------
// deriveEventMessage and diagnostic rendering

///|
test "projects without a projection map and skips every log-only event (surface.ts:119)" {
  let plain = user_event(0)
  assert_eq(
    @session.derive_event_message(plain),
    Some(user_message("m0", "u0")),
  )
  let empty : Map[@session.SessionSeq, @llm.Message] = Map([])
  assert_eq(
    @session.derive_event_message(plain, projected_messages=empty),
    Some(user_message("m0", "u0")),
  )
  // A boundary, an attempt and a log-only record all project to no message.
  assert_eq(@session.derive_event_message(turn_start_event(0)), None)
  assert_eq(
    @session.derive_event_message(
      event(0, @session.AssistantAttempt({ turn: 1, step: 1, stream: [], })),
    ),
    None,
  )
  assert_eq(
    @session.derive_event_message(
      event(
        0,
        @session.RequestContextRecord({
          provider: "provider",
          model: "model",
          context_window: None,
          system_prompt_update: None,
        }),
      ),
    ),
    None,
  )
}

///|
test "names every missing shadowed node in one rejection (surface.ts:342)" {
  let events = [
    user_event(0),
    user_event(1),
    user_event(2),
    replacement_event(3, "x", op=replace(0, 2), source_event_seqs=[0]),
  ]
  assert_true(fold_rejection(events).contains("missing 1, 2"))
}

///|
test "renders a rejection as its message text (surface.ts:43)" {
  match @session.fold_surface([markerless_user_event()]) {
    Ok(_) => fail("expected the fold to reject a markerless event")
    Err(error) => {
      assert_eq(
        error.message(),
        "session event \"user/message\" is surface-eligible and requires a surfaceOp marker",
      )
      assert_eq(Show::to_string(error), error.message())
    }
  }
}

///|
test "commits a validated candidate once the exact event reaches the log (surface.ts:631)" {
  let events : Array[@session.SessionEvent] = [user_event(0)]
  let surface = @session.SurfaceManager::new(events)
  assert_eq(manager_nodes(surface), seqs([0]))
  let candidate = user_event(1)
  match surface.validate_next(candidate) {
    Ok(_) => ()
    Err(error) => fail("unexpected candidate rejection: \{error.message()}")
  }
  // Before the log grows, the candidate is only pending.
  assert_eq(manager_nodes(surface), seqs([0]))
  events.push(candidate)
  // Once it lands at the exact expected seq the prepared plan is committed.
  assert_eq(manager_nodes(surface), seqs([0, 1]))
}
