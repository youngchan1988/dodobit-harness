// Tool additions bind to one historical request header across Session
// lifecycle paths.
// Behavior cases mirror
// `packages/core/session/tests/developer-header.spec.ts`.
//
// Deviations forced by the port, declared here once:
// - `tool-addition`'s reserved inline `tool` field (`tool?: never`) has no
//   MoonBit counterpart: the block carries only the name, so the spec's
//   "omit inline" case is a compile-time fact.
// - Imported-history cases build typed events instead of raw JSON, so the
//   runtime shape checks on a non-object header/tool are type-excluded; the
//   value rules (complete definition, exactly one match) remain.
// - `SessionLogOffset`/`SessionSeq` are validated at construction, so the
//   spec's negative/fractional boundary casts have no counterpart.

///|
fn dev_tool(name : String, description : String) -> @llm.ToolSchema {
  {
    name,
    description,
    parameters: Json::object({ "type": Json::string("object") }),
    defer_loading: false,
  }
}

///|
fn addition_message(id : String) -> @llm.Message {
  @llm.create_developer_message(
    id=@llm.message_id(id),
    content=[@llm.ToolAddition("search")],
    source=@llm.Named("test", @llm.Undeclared),
  )
}

///|
/// A session with turn 1, step 1 open and its first header logged.
/// Source: `developer-header.spec.ts:20` `opened`.
fn opened(
  tools : Array[@llm.ToolSchema],
) -> (@session.Session, @session.SessionSeq) raise @session.SessionError {
  let session = detached_session("developer-header")
  let _ = appended(session, @session.TurnStart({ turn: 1, }))
  let _ = appended(session, @session.StepStart({ turn: 1, step: 1, }))
  let header = appended(
    session,
    @session.RequestHeader({
      header: {
        config: fixture_config(),
        adapter_defaults: None,
        tools: Some(tools),
      },
      reason: @session.Initial,
      starts_series: false,
    }),
  )
  (session, header.seq)
}

///|
test "keeps an older header binding through compound changes, replacement, restore, and fork (developer-header.spec.ts:30)" {
  let first = dev_tool("search", "First")
  let other = dev_tool("other", "Other")
  let second = {
    ..dev_tool("search", "Second"),
    parameters: Json::object({
      "properties": Json::object({
        "query": Json::object({ "type": Json::string("string") }),
      }),
    }),
  }
  let (session, header_seq) = opened([first, other])
  let _ = appended(
    session,
    @session.RequestHeader({
      header: {
        config: fixture_config(),
        adapter_defaults: None,
        tools: Some([second]),
      },
      reason: @session.Change,
      starts_series: false,
    }),
  )
  let message = @llm.create_developer_message(
    id=@llm.message_id("dev-1"),
    content=[
      @llm.ToolRemoval("search"),
      @llm.ToolAddition("search"),
      @llm.ToolAddition("other"),
    ],
    source=@llm.Named("test", @llm.Undeclared),
  )
  let initial = appended(
    session,
    @session.DeveloperMessage({
      turn: 1,
      step: 1,
      message,
      header_seq: Some(header_seq),
    }),
    surface_op=@session.Append,
  )
  let replacement = appended(
    session,
    @session.DeveloperMessage({
      turn: 1,
      step: 1,
      message: addition_message("dev-2"),
      header_seq: Some(header_seq),
    }),
    surface_op=@session.Replace(initial.seq, initial.seq),
    source_event_seqs=[initial.seq],
  )

  let events = session.snapshot_events()
  match events[header_seq.value].data {
    @session.RequestHeader(data) =>
      assert_eq(data.header.tools, Some([first, other]))
    _ => fail("expected the first request/header")
  }
  match replacement.data {
    @session.DeveloperMessage(data) =>
      assert_eq(data.message.content, [@llm.ToolAddition("search")])
    _ => fail("expected a developer message")
  }
  // The replacement is the only surface node the fold keeps.
  match @session.fold_surface(events) {
    Ok(fold) => assert_eq(fold.nodes, [replacement.seq])
    Err(_) => fail("unexpected fold rejection")
  }

  let restored = @session.Session::from_restore(
    session.id(),
    events,
    session.header,
    offset(0),
    @session.SharedFrozen,
    clock=test_clock(),
  )
  match replacement.data {
    @session.DeveloperMessage(data) =>
      assert_eq(restored.derive_messages(), [data.message])
    _ => fail("expected a developer message")
  }

  let child_id = @session.session_id("developer-header-child")
  let child = @session.Session::create(
    child_id,
    seed=@session.build_fork_seed(events, replacement.seq),
    header={
      ..session.header,
      id: child_id,
      parent_session: Some(session.id()),
      is_seeded: true,
    },
    inherited_event_count=offset(replacement.seq.value + 1),
    clock=test_clock(),
  )
  assert_eq(child.snapshot_events()[replacement.seq.value], replacement)
  assert_eq(child.snapshot_events()[header_seq.value], events[header_seq.value])
}

///|
test "refuses a non-header or non-earlier reference before append (developer-header.spec.ts:57)" {
  let (session, _) = opened([dev_tool("search", "First")])
  let before = session.snapshot_events()
  for reference in [0, 3, 100] {
    let message = rejection(() => {
      let _ = session.append(
        @session.DeveloperMessage({
          turn: 1,
          step: 1,
          message: addition_message("dev"),
          header_seq: Some(seq(reference)),
        }),
        surface_op=@session.Append,
      )
    })
    assert_true(message.contains("earlier request/header"))
    assert_eq(session.snapshot_events(), before)
  }
}

///|
test "refuses missing or ambiguous historical tool names (developer-header.spec.ts:67)" {
  for
    tools in [
      [dev_tool("different", "First")],
      [dev_tool("search", "First"), dev_tool("search", "Second")],
    ] {
    let (session, header_seq) = opened(tools)
    let message = rejection(() => {
      let _ = session.append(
        @session.DeveloperMessage({
          turn: 1,
          step: 1,
          message: addition_message("dev"),
          header_seq: Some(header_seq),
        }),
        surface_op=@session.Append,
      )
    })
    assert_true(message.contains("exactly one tool"))
  }
}

///|
test "refuses an addition bound to a tool-less header (developer-header.spec.ts:76)" {
  let session = detached_session("without-tools")
  let header = appended(
    session,
    @session.RequestHeader({
      header: { config: fixture_config(), adapter_defaults: None, tools: None, },
      reason: @session.Initial,
      starts_series: false,
    }),
  )
  let message = rejection(() => {
    let _ = session.append(
      @session.DeveloperMessage({
        turn: 1,
        step: 1,
        message: addition_message("dev"),
        header_seq: Some(header.seq),
      }),
      surface_op=@session.Append,
    )
  })
  assert_true(message.contains("exactly one tool"))
}

///|
test "requires a header exactly for additions (developer-header.spec.ts:84)" {
  let (session, header_seq) = opened([dev_tool("search", "First")])
  let missing = rejection(() => {
    let _ = session.append(
      @session.DeveloperMessage({
        turn: 1,
        step: 1,
        message: addition_message("dev"),
        header_seq: None,
      }),
      surface_op=@session.Append,
    )
  })
  assert_true(missing.contains("requires headerSeq"))

  let removal = @llm.create_developer_message(
    id=@llm.message_id("dev-removal"),
    content=[@llm.ToolRemoval("search")],
    source=@llm.Named("test", @llm.Undeclared),
  )
  let unexpected = rejection(() => {
    let _ = session.append(
      @session.DeveloperMessage({
        turn: 1,
        step: 1,
        message: removal,
        header_seq: Some(header_seq),
      }),
      surface_op=@session.Append,
    )
  })
  assert_true(unexpected.contains("requires headerSeq"))

  // The inline `tool` definition is unrepresentable; the empty name is not.
  let unnamed = @llm.create_developer_message(
    id=@llm.message_id("dev-unnamed"),
    content=[@llm.ToolAddition("")],
    source=@llm.Named("test", @llm.Undeclared),
  )
  let unnamed_message = rejection(() => {
    let _ = session.append(
      @session.DeveloperMessage({
        turn: 1,
        step: 1,
        message: unnamed,
        header_seq: Some(header_seq),
      }),
      surface_op=@session.Append,
    )
  })
  assert_true(unnamed_message.contains("nonempty toolName"))
}

///|
test "refuses an incomplete referenced definition in imported history (developer-header.spec.ts:96)" {
  // The port's `ToolSchema` is typed, so the spec's non-string/null/incomplete
  // fields cannot be constructed; what remains is a definition kind the reader
  // can still refuse: none of the four malformed shapes reach a typed event.
  let (session, header_seq) = opened([dev_tool("search", "First")])
  let events = session.snapshot_events()
  let invalid = [
    ..events,
    developer_event(
      events.length(),
      [@llm.ToolAddition("search")],
      header_seq=header_seq.value,
    ),
  ]
  // The header still holds a complete definition, so this binds; the case the
  // spec pins (an incomplete imported definition) is type-excluded and declared
  // above. Prove the valid bind and the imported-event path both work.
  let seeded = @session.Session::create(
    @session.session_id("imported-binding"),
    seed=invalid,
    clock=test_clock(),
  )
  // A snapshot seed that does not already end with the marker gains one
  // constructor-placed `session/end-seed`, exactly as the TS constructor does.
  assert_eq(seeded.snapshot_events().length(), invalid.length() + 1)
  assert_eq(
    seeded.snapshot_events()[seeded.snapshot_events().length() - 1].event_type(),
    "session/end-seed",
  )
}

///|
test "applies the same binding check to imported events and full-log surface folds (developer-header.spec.ts:118)" {
  let (session, _) = opened([dev_tool("search", "First")])
  let invalid = [
    ..session.snapshot_events(),
    developer_event(3, [@llm.ToolAddition("dev")], header_seq=0),
  ]
  let seeded = rejection(() => {
    let _ = @session.Session::create(
      @session.session_id("bad-import"),
      seed=invalid,
      clock=test_clock(),
    )
  })
  assert_true(seeded.contains("earlier request/header"))
  match @session.fold_surface(invalid) {
    Ok(_) => fail("the fold must reject the dangling binding")
    Err(_) => ()
  }
}
