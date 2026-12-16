// Blackbox tests for `Session`: the append-only log, seed validation, header
// handling, and the derived-message cache.
// Behavior cases mirror `packages/core/session/tests/session.spec.ts`.
//
// Deviations forced by the port, all listed in `session.mbt`'s file header and
// repeated at the case they affect:
// - No `Object.freeze` / `Object.isFrozen`: the append-only contract is tested
//   through its OBSERVABLE form — a snapshot another holder keeps, and the log
//   itself, do not change when a caller mutates what it was handed.
// - No raw JSON seed: `SessionEvent` is typed, so the "not losslessly
//   JSON-serializable" cases have no producer.
// - No `Date.now()`: every fixture reads the fixed test clock, so a
//   synthesized header and an appended event carry `fixture_time`.

///|
test "exposes one stable surface view over the session log (session.spec.ts:17)" {
  let session = detached_session("surface-view")
  let surface = session.surface()
  // The handle taken BEFORE the appends observes them: it is the session's one
  // live surface, not a copy.
  let _ = append_user(session, "u1", "hello")
  assert_eq(manager_nodes(surface).map(fn(node) { node.value }), [0])
}

///|
test "derives message history from the event log (session.spec.ts:25)" {
  let session = detached_session("s1")
  let _ = appended(session, @session.TurnStart({ turn: 1, }))
  let _ = append_user(session, "u1", "hello")
  // Raw chunks must NOT appear in derived history.
  let _ = appended(
    session,
    @session.AssistantAttempt({
      turn: 1,
      step: 1,
      stream: [@llm.Run(@llm.TextRun(1L, 0, [], ["hi"]))],
    }),
  )
  let _ = appended(
    session,
    @session.AssistantMessage({
      turn: 1,
      step: 1,
      message: @llm.create_assistant_message(
        id=@llm.message_id("a1"),
        content=[
          text("let me check"),
          @llm.ToolCall({
            id: @llm.tool_call_id("c1"),
            name: "echo",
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
  let _ = appended(
    session,
    @session.ToolResult({
      turn: 1,
      step: 1,
      message: tool_result_message("t1", "c1", "ok", false),
      error: None,
      meta: None,
    }),
    surface_op=@session.Append,
  )
  let _ = appended(
    session,
    @session.TurnEnd({ turn: 1, reason: @session.Completed, }),
  )

  let messages = session.derive_messages()
  assert_eq(roles(messages), [@llm.User, @llm.Assistant, @llm.Tool])
  assert_eq(messages[1].content.length(), 2)
  assert_eq(messages[2].role, @llm.Tool)
  assert_eq(messages[2].tool_call_id, Some(@llm.tool_call_id("c1")))
  assert_eq(messages[2].is_error, Some(false))
  assert_eq(messages[2].content, [text("ok")])
}

///|
test "accepts and round-trips a max-tokens turn/end reason (session.spec.ts:67)" {
  // The max-tokens reason carries no extra data, so it must append and persist
  // like any other reason.
  let session = detached_session("max-tokens")
  let _ = appended(session, @session.TurnStart({ turn: 1, }))
  let _ = appended(
    session,
    @session.TurnEnd({ turn: 1, reason: @session.MaxTokens, }),
  )
  let events = session.snapshot_events()
  assert_eq(
    events[1].data,
    @session.TurnEnd({ turn: 1, reason: @session.MaxTokens, }),
  )
}

///|
test "round-trips an aborted turn with its cancellation cause (session.spec.ts:80)" {
  let session = detached_session("aborted")
  let _ = appended(session, @session.TurnStart({ turn: 1, }))
  let _ = appended(
    session,
    @session.TurnEnd({
      turn: 1,
      reason: @session.Aborted(@session.Cause(@session.User)),
    }),
  )
  let replayed = seeded_session("aborted-replay", session.snapshot_events())
  assert_eq(
    replayed.snapshot_events() |> fn(events) { take(events, 2) },
    session.snapshot_events(),
  )
  assert_eq(
    replayed.snapshot_events()[1].data,
    @session.TurnEnd({
      turn: 1,
      reason: @session.Aborted(@session.Cause(@session.User)),
    }),
  )
}

///|
test "renders injected-context and user messages as plain user content (session.spec.ts:91)" {
  let session = detached_session("s2")
  let _ = appended(
    session,
    @session.UserMessage(
      user_message_from(
        "c1",
        "file changed: a.ts",
        @llm.Named("watcher", @llm.Undeclared),
      ),
    ),
    surface_op=@session.Append,
  )
  let _ = appended(
    session,
    @session.UserMessage(user_message_from("s1", "focus on tests", @llm.User)),
    surface_op=@session.Append,
  )
  let messages = session.derive_messages()
  assert_eq(roles(messages), [@llm.User, @llm.User])
  assert_eq(messages[0].content, [text("file changed: a.ts")])
  assert_eq(messages[1].content, [text("focus on tests")])
}

///|
test "keeps the exact identified context message in durable history and projection (session.spec.ts:109)" {
  let session = detached_session("s2-raw")
  let message = user_message_from(
    "ctx",
    "<system-reminder>Additional instructions from: pkg/AGENTS.md</system-reminder>",
    @llm.Named("agent-instructions", @llm.Undeclared),
  )
  let _ = appended(
    session,
    @session.UserMessage(message),
    surface_op=@session.Append,
  )
  assert_eq(session.derive_messages(), [message])
  assert_eq(session.snapshot_events()[0].data, @session.UserMessage(message))
}

///|
test "replays identically from a seeded event log (session.spec.ts:122)" {
  let original = detached_session("s3")
  let _ = appended(original, @session.TurnStart({ turn: 1, }))
  let _ = append_user(original, "u1", "q")
  let _ = appended(
    original,
    @session.AssistantMessage({
      turn: 1,
      step: 1,
      message: assistant_message("a1", "a"),
      stream: [],
      usage: None,
      interrupted: false,
    }),
    surface_op=@session.Append,
  )
  let _ = appended(
    original,
    @session.TurnEnd({ turn: 1, reason: @session.Completed, }),
  )

  let replayed = seeded_session("s3-replay", original.snapshot_events())
  assert_eq(replayed.derive_messages(), original.derive_messages())
  // The seed verbatim, plus the end-seed event the constructor appends.
  assert_eq(
    replayed.snapshot_events()
    |> fn(events) { take(events, original.seq().value) },
    original.snapshot_events(),
  )
  assert_eq(replayed.seq().value, original.seq().value + 1)
  assert_eq(replayed.first_live_seq.value, original.seq().value)
}

///|
test "marks an explicitly empty seed without marking a fresh session (session.spec.ts:150)" {
  let fresh = detached_session("fresh-empty")
  assert_eq(fresh.snapshot_events(), [])

  let resumed = seeded_session("resumed-empty", [])
  assert_eq(resumed.first_live_seq.value, 0)
  assert_eq(resumed.snapshot_events(), [
    event(0, @session.SessionEndSeed({ inherited: false, })),
  ])

  let reopened = seeded_session("reopened-empty", resumed.snapshot_events())
  assert_eq(reopened.first_live_seq.value, 1)
  assert_eq(reopened.snapshot_events(), resumed.snapshot_events())
}

///|
test "rejects pre-provider request headers and unidentified messages on seed/load (session.spec.ts:165)" {
  // A request header whose config carries no provider/model is not a route the
  // loop can replay.
  let no_route = [
    request_header_event(
      0,
      {
        config: {
          provider: "",
          model: "",
          reasoning_effort: None,
          temperature: None,
          max_tokens: None,
          stop: None,
        },
        adapter_defaults: None,
        tools: None,
      },
      @session.Initial,
    ),
  ]
  assert_eq(
    rejection(() => {
      let _ = seeded_session("old-header", no_route)
    }),
    "seed request/header at index 0 lacks provider/model",
  )

  let no_message_id = [
    event(
      0,
      @session.AssistantMessage({
        turn: 1,
        step: 1,
        message: @llm.create_assistant_message(
          id=@llm.message_id(""),
          content=[text("old")],
          provider="mock",
          model="mock",
        ),
        stream: [],
        usage: None,
        interrupted: false,
      }),
      op=@session.Append,
    ),
  ]
  assert_eq(
    rejection(() => {
      let _ = seeded_session("old-assistant", no_message_id)
    }),
    "seed assistant/message at index 0 lacks an identified message",
  )
}

///|
test "validates assistant settlement fields without replaying embedded streams (session.spec.ts:195)" {
  for
    invalid in [
      ({ turn: -1, step: 1, stream: [], } : @session.AssistantAttemptData),
      ({ turn: 1, step: -1, stream: [], } : @session.AssistantAttemptData),
    ] {
    let bad = [event(0, @session.AssistantAttempt(invalid))]
    assert_true(
      rejection(() => {
        let _ = seeded_session("invalid-restored-assistant-stream", bad)
      }).contains("invalid settlement fields"),
    )
  }
}

///|
test "adopts a restored seed and snapshots a created seed (session.spec.ts:195, :869)" {
  // The one behavioral difference between `from_restore` and `create`: the
  // restore ADOPTS the caller's event graph, the snapshot detaches it.
  let adopted_stream : Array[@llm.AssistantStreamRecord] = [
    @llm.Run(@llm.TextRun(1L, 0, [], ["streamed"])),
  ]
  let header : @session.SessionHeader = {
    version: @session.SESSION_FORMAT_VERSION,
    id: @session.session_id("adopt-vs-snapshot"),
    created_at: 1L,
    cwd: None,
    parent_session: None,
    is_seeded: false,
    origin: None,
    delegation_depth: None,
    agent_preset: None,
  }
  let restored = @session.Session::from_restore(
    @session.session_id("adopt-vs-snapshot"),
    [
      event(
        0,
        @session.AssistantAttempt({ turn: 1, step: 1, stream: adopted_stream, }),
      ),
    ],
    header,
    offset(0),
    @session.Detached,
    clock=test_clock(),
  )
  adopted_stream.push(@llm.Run(@llm.TextRun(2L, 1, [], ["late"])))

  let snapshot_stream : Array[@llm.AssistantStreamRecord] = [
    @llm.Run(@llm.TextRun(1L, 0, [], ["streamed"])),
  ]
  let snapshotted = seeded_session("snapshot", [
    event(
      0,
      @session.AssistantAttempt({ turn: 1, step: 1, stream: snapshot_stream, }),
    ),
  ])
  snapshot_stream.push(@llm.Run(@llm.TextRun(2L, 1, [], ["late"])))

  let stream_of = fn(session : @session.Session) {
    match session.snapshot_events()[0].data {
      @session.AssistantAttempt(data) => data.stream.length()
      _ => -1
    }
  }
  // The restored session sees the later mutation; the snapshotting one does not.
  assert_eq(stream_of(restored), 2)
  assert_eq(stream_of(snapshotted), 1)
}

///|
test "snapshots the seed: a later mutation of the original cannot reach the log (session.spec.ts:869)" {
  let seed_content : Array[@llm.ContentBlock] = [text("original")]
  let seed = [
    event(0, @session.TurnStart({ turn: 1, })),
    event(
      1,
      @session.UserMessage(
        @llm.create_user_message(
          id=@llm.message_id("seed-input"),
          content=seed_content,
          source=@llm.User,
        ),
      ),
      op=@session.Append,
    ),
    event(2, @session.TurnEnd({ turn: 1, reason: @session.Completed, })),
  ]
  let session = seeded_session("seed-snapshot", seed)
  seed_content.push(text("injected"))

  let logged = session.snapshot_events()[1]
  match logged.data {
    @session.UserMessage(message) =>
      assert_eq(message.content, [text("original")])
    _ => fail("expected the seed's user/message to be logged")
  }
}

///|
test "rejects a surface-eligible append with no surfaceOp marker (session.spec.ts:630)" {
  let session = detached_session("s5b")
  let _ = appended(session, @session.TurnStart({ turn: 1, }))
  assert_true(
    rejection(() => {
      let _ = appended(session, @session.UserMessage(user_message("u1", "hi")))
    }).contains("surface-eligible and requires a surfaceOp marker"),
  )
  // The rejected append never entered the log (only turn/start is present).
  assert_eq(session.snapshot_events().length(), 1)
}

///|
test "rejects surface metadata on a non-surface append (session.spec.ts:1012)" {
  let session = detached_session("non-surface-metadata")
  assert_true(
    rejection(() => {
      let _ = appended(
        session,
        @session.TurnStart({ turn: 1, }),
        surface_op=@session.Append,
      )
    }).contains("not surface-eligible and cannot carry surfaceOp"),
  )
  assert_eq(session.snapshot_events(), [])
}

///|
test "validates seed events: rejects a non-contiguous seq (session.spec.ts:659)" {
  let gap = [
    event(0, @session.TurnStart({ turn: 1, })),
    event(5, @session.TurnEnd({ turn: 1, reason: @session.Completed, })),
  ]
  assert_true(
    rejection(() => {
      let _ = seeded_session("seed-gap", gap)
    }).contains("seed must be contiguous from 0"),
  )
}

///|
test "validates seed events: rejects a surface-eligible event missing its marker (session.spec.ts:667)" {
  // Such a seed would load fine but vanish from `derive_messages()`, so a
  // resume/fork would silently lose history.
  let markerless = [
    event(0, @session.TurnStart({ turn: 1, })),
    event(1, @session.UserMessage(user_message("u1", "hi"))),
    event(2, @session.TurnEnd({ turn: 1, reason: @session.Completed, })),
  ]
  assert_true(
    rejection(() => {
      let _ = seeded_session("seed-no-marker", markerless)
    }).contains("requires a surfaceOp marker"),
  )
}

///|
test "validates seed events: rejects a non-surface event carrying a marker (session.spec.ts:1012)" {
  let marked = [event(0, @session.TurnStart({ turn: 1, }), op=@session.Append)]
  assert_true(
    rejection(() => {
      let _ = seeded_session("non-surface-metadata-seed", marked)
    }).contains("not surface-eligible and cannot carry surfaceOp"),
  )
}

///|
test "accepts a well-formed contiguous seed (session.spec.ts:682)" {
  let seed = [
    event(0, @session.TurnStart({ turn: 1, })),
    event(1, @session.UserMessage(user_message("u1", "hi")), op=@session.Append),
    event(2, @session.TurnEnd({ turn: 1, reason: @session.Completed, })),
  ]
  let session = seeded_session("seed-ok", seed)
  assert_eq(session.snapshot_events() |> fn(events) { take(events, 3) }, seed)
  assert_eq(session.first_live_seq.value, 3)
}

///|
test "rejects event-specific malformed message shapes on seed/load (session.spec.ts:278)" {
  let cases : Array[(String, @session.SessionEvent, String)] = [
    (
      "user role",
      event(
        0,
        @session.UserMessage(assistant_message("m", "content")),
        op=@session.Append,
      ),
      "seed user/message at index 0 message must have role \"user\"",
    ),
    (
      "assistant source",
      event(
        0,
        @session.AssistantMessage({
          turn: 1,
          step: 1,
          message: @llm.create_assistant_message(
            id=@llm.message_id("m"),
            content=[text("content")],
            provider="",
            model="",
          ),
          stream: [],
          usage: None,
          interrupted: false,
        }),
        op=@session.Append,
      ),
      "seed assistant/message at index 0 message must have model source",
    ),
    (
      "system role",
      event(
        0,
        @session.SystemMessage({
          turn: 1,
          step: 1,
          message: user_message_from(
            "m",
            "content",
            @llm.Named("prompt", @llm.Undeclared),
          ),
        }),
        op=@session.Append,
      ),
      "seed system/message at index 0 message must have role \"system\"",
    ),
    (
      "system source",
      event(
        0,
        @session.SystemMessage({
          turn: 1,
          step: 1,
          message: @llm.create_message(
            id=@llm.message_id("m"),
            role=@llm.System,
            content=[text("content")],
            source=@llm.Named("prompt", @llm.Undeclared),
          ),
        }),
        op=@session.Append,
      ),
      "seed system/message at index 0 message must have system-prompt source",
    ),
    (
      "tool source",
      event(
        0,
        @session.ToolResult({
          turn: 1,
          step: 1,
          message: {
            ..@llm.create_tool_result_message(id=@llm.message_id("m"), input={
              call_id: @llm.tool_call_id("call"),
              content: [text("content")],
              is_error: false,
            }),
            source: @llm.User,
          },
          error: None,
          meta: None,
        }),
        op=@session.Append,
      ),
      "seed tool/result at index 0 message must have tool source",
    ),
    (
      "tool role",
      event(
        0,
        @session.ToolResult({
          turn: 1,
          step: 1,
          message: {
            ..@llm.create_tool_result_message(id=@llm.message_id("m"), input={
              call_id: @llm.tool_call_id("call"),
              content: [text("result")],
              is_error: false,
            }),
            role: @llm.User,
          },
          error: None,
          meta: None,
        }),
        op=@session.Append,
      ),
      "seed tool/result at index 0 message must have role \"tool\"",
    ),
    (
      "tool correlation",
      event(
        0,
        @session.ToolResult({
          turn: 1,
          step: 1,
          // The message answers "call"; the source claims a different id.
          message: {
            ..@llm.create_tool_result_message(id=@llm.message_id("m"), input={
              call_id: @llm.tool_call_id("call"),
              content: [text("result")],
              is_error: false,
            }),
            source: @llm.Tool(@llm.tool_call_id("other-call")),
          },
          error: None,
          meta: None,
        }),
        op=@session.Append,
      ),
      "seed tool/result at index 0 message has mismatched tool call ids",
    ),
  ]

  for index, (name, invalid, expected) in cases {
    assert_eq(
      rejection(() => {
        let _ = seeded_session("invalid-\{index}-\{name}", [invalid])
      }),
      expected,
    )
  }
}

///|
test "rejects historical or invalid request-header lifecycle markers on seed/load (session.spec.ts:506, :535)" {
  // The `reason` and `startsSeries` membership tests the spec exercises are
  // compile-time facts in the port: `RequestHeaderReason` IS the four accepted
  // names, and `starts_series` is the {absent, true} encoding. What remains
  // reachable is an empty `reasoningEffort` and an unfounded adapter default.
  let empty_effort = [
    request_header_event(
      0,
      {
        config: {
          provider: "mock",
          model: "model",
          reasoning_effort: Some(@llm.reasoning_effort_id("")),
          temperature: None,
          max_tokens: None,
          stop: None,
        },
        adapter_defaults: None,
        tools: None,
      },
      @session.Initial,
    ),
  ]
  assert_eq(
    rejection(() => {
      let _ = seeded_session("invalid-reasoning-effort", empty_effort)
    }),
    "seed request/header at index 0 has an invalid reasoningEffort",
  )

  let unfounded_default = [
    request_header_event(
      0,
      {
        config: {
          provider: "mock",
          model: "model",
          reasoning_effort: None,
          temperature: None,
          max_tokens: None,
          stop: None,
        },
        adapter_defaults: Some({ reasoning_effort: true, max_tokens: false, }),
        tools: None,
      },
      @session.Initial,
    ),
  ]
  assert_eq(
    rejection(() => {
      let _ = seeded_session("invalid-adapter-defaults", unfounded_default)
    }),
    "seed request/header at index 0 has invalid adapterDefaults",
  )
}

///|
test "round-trips a non-empty reasoning effort (session.spec.ts:506)" {
  let valid = [
    request_header_event(
      0,
      {
        config: {
          provider: "mock",
          model: "model",
          reasoning_effort: Some(@llm.reasoning_effort_id("adapter-owned")),
          temperature: None,
          max_tokens: None,
          stop: None,
        },
        adapter_defaults: None,
        tools: None,
      },
      @session.Initial,
    ),
  ]
  assert_eq(
    seeded_session("reasoning-effort", valid).snapshot_events()[0],
    valid[0],
  )
}

///|
test "round-trips adapter-default markers (session.spec.ts:535)" {
  let valid = [
    request_header_event(
      0,
      {
        config: {
          provider: "mock",
          model: "model",
          reasoning_effort: None,
          temperature: None,
          max_tokens: Some(256000),
          stop: None,
        },
        adapter_defaults: Some({ reasoning_effort: false, max_tokens: true, }),
        tools: None,
      },
      @session.Initial,
    ),
  ]
  assert_eq(
    seeded_session("adapter-defaults", valid).snapshot_events()[0],
    valid[0],
  )
}

///|
test "isolates the log from a caller mutating a held derivation (session.spec.ts:569)" {
  let session = detached_session("s4")
  let _ = append_user(session, "u1", "original")
  let _ = appended(
    session,
    @session.ToolResult({
      turn: 1,
      step: 1,
      message: tool_result_message("t1", "c1", "tool out", false),
      error: None,
      meta: None,
    }),
    surface_op=@session.Append,
  )
  let before = session.snapshot_events()

  // The returned ARRAY is the caller's own snapshot: shrinking it is the
  // caller's business and never reaches the cache or the log.
  let messages = session.derive_messages()
  let _ = messages.pop()

  assert_eq(session.snapshot_events(), before)
  // A fresh derivation still reflects the original content and order.
  assert_eq(session.derive_messages()[0].content, [text("original")])
}

///|
test "returns an event-array snapshot that does not grow after append (session.spec.ts:1059)" {
  let session = detached_session("events-snapshot")
  let _ = appended(session, @session.TurnStart({ turn: 1, }))
  let before = session.snapshot_events()

  let _ = appended(
    session,
    @session.TurnEnd({ turn: 1, reason: @session.Completed, }),
  )
  let after = session.snapshot_events()
  assert_eq(before.length(), 1)
  assert_eq(after.length(), 2)
}

///|
test "reads one event without materializing an array and snapshots half-open ranges (session.spec.ts:1079)" {
  let session = detached_session("event-reads")
  let start = appended(session, @session.TurnStart({ turn: 1, }))
  let end = appended(
    session,
    @session.TurnEnd({ turn: 1, reason: @session.Completed, }),
  )

  assert_eq(session.event_at(seq(0)), Some(start))
  assert_eq(session.event_at(seq(1)), Some(end))
  assert_eq(session.event_at(seq(2)), None)

  let range = session.snapshot_events(from=offset(1), to=offset(2))
  assert_eq(range, [end])

  let _ = appended(session, @session.TurnStart({ turn: 2, }))
  assert_eq(range, [end])
}

///|
test "reads the session header and id a synthesis or an explicit header produced (session.spec.ts:1096, :1401)" {
  // A bare session synthesizes a current-version header.
  let bare = detached_session("bare")
  assert_eq(bare.header.version, @session.SESSION_FORMAT_VERSION)
  assert_eq(bare.id(), @session.session_id("bare"))
  assert_eq(bare.header.is_seeded, false)
  assert_eq(bare.header.created_at, fixture_time)
  assert_eq(bare.header.cwd, None)

  // An explicitly supplied header is validated and kept.
  let supplied : @session.SessionHeader = {
    version: @session.SESSION_FORMAT_VERSION,
    id: @session.session_id("header-owned"),
    created_at: 123L,
    cwd: Some("/accepted"),
    parent_session: Some(@session.session_id("parent")),
    is_seeded: true,
    origin: None,
    delegation_depth: None,
    agent_preset: None,
  }
  let session = @session.Session::create(
    @session.session_id("header-owned"),
    seed=[],
    header=supplied,
    inherited_event_count=offset(0),
    clock=test_clock(),
  )
  assert_eq(session.header, supplied)
  assert_eq(session.id(), @session.session_id("header-owned"))
}

///|
test "rejects an invalid or mismatched supplied header (session.spec.ts:1124, :1166)" {
  let base : @session.SessionHeader = {
    version: @session.SESSION_FORMAT_VERSION,
    id: @session.session_id("header-shape"),
    created_at: 123L,
    cwd: None,
    parent_session: None,
    is_seeded: false,
    origin: None,
    delegation_depth: None,
    agent_preset: None,
  }
  let cases : Array[(@session.SessionHeader, String)] = [
    (
      { ..base, version: @session.SESSION_FORMAT_VERSION + 1, },
      "header version",
    ),
    ({ ..base, id: @session.session_id("other"), }, "does not match session id"),
    (
      { ..base, created_at: -1L, },
      "createdAt must be a non-negative safe integer",
    ),
    ({ ..base, cwd: Some("relative"), }, "cwd must be an absolute path"),
    ({ ..base, cwd: Some("C:\\work"), }, ""),
    (
      { ..base, delegation_depth: Some(-1), },
      "delegationDepth must be a non-negative safe integer",
    ),
  ]
  for index, (header, expected) in cases {
    let message = rejection(() => {
      let _ = @session.Session::create(
        @session.session_id("header-shape"),
        header~,
        clock=test_clock(),
      )
    })
    if expected == "" {
      // An absolute Windows path is accepted: the port takes the
      // platform-independent subset of both the POSIX and Win32 rules.
      assert_eq(message, "accepted")
    } else {
      assert_true(message.contains(expected), msg="\{index}: \{message}")
    }
  }
}

///|
test "adopts exclusively owned events and keeps snapshots detached (session.spec.ts:449)" {
  let owned = event(
    0,
    @session.UserMessage(user_message("owned-message", "owned")),
    op=@session.Append,
  )
  // Adoption validates and returns the SAME event.
  assert_eq(@session.adopt_session_event(owned), owned)

  let source = event(
    0,
    @session.UserMessage(user_message("m", "owned")),
    op=@session.Append,
  )
  let snapshot = @session.snapshot_session_event(source)
  assert_eq(snapshot, source)

  // A malformed message is rejected before it can be adopted.
  let malformed = event(
    0,
    @session.UserMessage(assistant_message("wrong-role", "x")),
    op=@session.Append,
  )
  assert_eq(
    rejection(() => {
      let _ = @session.adopt_session_event(malformed)
    }),
    "session event at seq 0 message must have role \"user\"",
  )
}

///|
test "adopts a system/message under the plugin-source rule (session.spec.ts:473)" {
  let adopted = @session.adopt_session_event(
    event(
      0,
      @session.SystemMessage({
        turn: 1,
        step: 1,
        message: system_message("s", "You are terse."),
      }),
      op=@session.Append,
    ),
  )
  assert_eq(
    adopted.data,
    @session.SystemMessage({
      turn: 1,
      step: 1,
      message: system_message("s", "You are terse."),
    }),
  )
}

///|
test "rejects a seeded header without a seed or an inherited count (index.ts:595)" {
  let id = @session.session_id("seeded-guards")
  let seeded : @session.SessionHeader = {
    version: @session.SESSION_FORMAT_VERSION,
    id,
    created_at: 1L,
    cwd: None,
    parent_session: None,
    is_seeded: true,
    origin: None,
    delegation_depth: None,
    agent_preset: None,
  }
  // A `is_seeded` header without an explicit seed.
  assert_eq(
    rejection(() => {
      let _ = @session.Session::create(id, header=seeded, clock=test_clock())
    }),
    "seeded session requires an explicit constructor seed",
  )
  // With a seed but no inherited count.
  assert_eq(
    rejection(() => {
      let _ = @session.Session::create(
        id,
        seed=[event(0, @session.TurnStart({ turn: 1, }))],
        header=seeded,
        clock=test_clock(),
      )
    }),
    "seeded session requires an inherited event count",
  )
  // A count past the end of the seed.
  assert_eq(
    rejection(() => {
      let _ = @session.Session::create(
        id,
        seed=[event(0, @session.TurnStart({ turn: 1, }))],
        header=seeded,
        inherited_event_count=offset(5),
        clock=test_clock(),
      )
    }),
    "session inherited event count exceeds its event log",
  )
  // A seeded snapshot whose count does not cover the whole seed.
  assert_eq(
    rejection(() => {
      let _ = @session.Session::create(
        id,
        seed=[
          event(0, @session.TurnStart({ turn: 1, })),
          event(1, @session.TurnEnd({ turn: 1, reason: @session.Completed, })),
        ],
        header=seeded,
        inherited_event_count=offset(0),
        clock=test_clock(),
      )
    }),
    "seeded session constructor seed must equal its inherited prefix or mark its inherited cut",
  )
}

///|
test "rejects an unseeded header claiming an inherited prefix (index.ts:602)" {
  let unseeded : @session.SessionHeader = {
    version: @session.SESSION_FORMAT_VERSION,
    id: @session.session_id("unseeded-guard"),
    created_at: 1L,
    cwd: None,
    parent_session: None,
    is_seeded: false,
    origin: None,
    delegation_depth: None,
    agent_preset: None,
  }
  assert_eq(
    rejection(() => {
      let _ = @session.Session::create(
        @session.session_id("unseeded-guard"),
        header=unseeded,
        inherited_event_count=offset(1),
        clock=test_clock(),
      )
    }),
    "unseeded session inherited event count must be 0",
  )
}

///|
test "splits a forked child's own events from its inherited prefix (index.ts:663, :673)" {
  let store = test_store()
  let parent = create_session(store, "own-events-parent")
  append_closed_turn(parent, 1, "inherited")
  let child = store.fork(
    @session.Live(parent),
    child_session_id=@session.session_id("own-events-child"),
  )

  // The child's constructor appended one tagged marker at its inherited cut.
  let own = child.own_events()
  assert_eq(own.length(), 1)
  assert_eq(own[0].data, @session.SessionEndSeed({ inherited: true, }))
  assert_eq(own[0].seq.value, child.inherited_event_count.value)

  // Every inherited position belongs to the parent; the marker at the cut is
  // the child's own, and the next free position is not yet an event.
  let cut = child.inherited_event_count.value
  assert_false(child.is_own_seq(seq(0)))
  assert_false(child.is_own_seq(seq(cut - 1)))
  assert_true(child.is_own_seq(seq(cut)))
  assert_false(child.is_own_seq(seq(child.seq().value)))
}

///|
test "renders a session error's message and fork code (index.ts:894, :895)" {
  let plain : @session.SessionError = @session.Rejected("plain failure")
  assert_eq(plain.message(), "plain failure")
  assert_eq(Show::to_string(plain), "plain failure")
  // A non-fork rejection carries no code — the arm a fork-code reader must not
  // mistake for a fork failure.
  assert_eq(plain.fork_code(), None)
}

///|
test "names the expected role in a message-shape rejection (index.ts:343)" {
  let wrong = event(
    0,
    @session.AssistantMessage({
      turn: 1,
      step: 1,
      message: user_message("m", "content"),
      stream: [],
      usage: None,
      interrupted: false,
    }),
    op=@session.Append,
  )
  assert_eq(
    rejection(() => {
      let _ = seeded_session("wrong-assistant-role", [wrong])
    }),
    "seed assistant/message at index 0 message must have role \"assistant\"",
  )
}

///|
test "rejects an appended request header with an empty tool list (index.ts:748)" {
  // The append-time data validation is the same one the seed path applies, so a
  // header the log could not store is refused at the source.
  let session = detached_session("append-empty-tools")
  let header : @session.EpochHeader = {
    config: {
      provider: "mock",
      model: "model",
      reasoning_effort: None,
      temperature: None,
      max_tokens: None,
      stop: None,
    },
    adapter_defaults: None,
    tools: Some([]),
  }
  assert_eq(
    rejection(() => {
      let _ = session.append(
        @session.RequestHeader({
          header,
          reason: @session.Initial,
          starts_series: false,
        }),
      )
    }),
    "session event \"request/header\" at seq 0 must omit empty tools",
  )
  assert_eq(session.snapshot_events(), [])
}

///|
test "snapshots append data: mutating the caller's JSON container cannot reach the log (session.spec.ts:891)" {
  // The TS snapshots `data` with `snapshotJsonValue` at the append boundary
  // (`index.ts:729`), so the value the log validates is the value it keeps.
  let session = detached_session("append-json-snapshot")

  let items : Array[Json] = [Json::string("original")]
  let payload = Json::array(items)
  let nested : Map[String, Json] = Map([])
  nested["value"] = Json::string("original")
  let object = Json::object(nested)

  let event = appended(
    session,
    @session.Extension(
      "test/branches",
      Json::object({ "items": payload, "nested": object }),
    ),
  )

  // Mutate the containers the caller passed, after the append returned.
  items.push(Json::string("injected"))
  nested["injected"] = Json::string("late")

  let logged = match session.snapshot_events()[0].data {
    @session.Extension(_, value) => value
    _ => fail("expected the appended extension event")
  }
  // `\{"items": [..], "nested": {"value": ..}}` with nothing appended.
  assert_eq(
    logged,
    Json::object({
      "items": Json::array([Json::string("original")]),
      "nested": Json::object({ "value": Json::string("original") }),
    }),
  )
  // The returned event carries the snapshot too, not the caller's object.
  assert_eq(event.data, session.snapshot_events()[0].data)
}

///|
test "snapshots append data: a nested message array is detached (session.spec.ts:891)" {
  // An embedded assistant stream is the message-owned array a caller builds by
  // hand: unlike `@llm.create_user_message`, which copies its content, the
  // data record is a plain struct literal, so this array only detaches at the
  // append boundary.
  let session = detached_session("append-stream-snapshot")
  let stream : Array[@llm.AssistantStreamRecord] = [
    @llm.Run(@llm.TextRun(1L, 0, [], ["original"])),
  ]
  let _ = appended(
    session,
    @session.AssistantMessage({
      turn: 1,
      step: 1,
      message: assistant_message("a1", "reply"),
      stream,
      usage: None,
      interrupted: false,
    }),
    surface_op=@session.Append,
  )

  stream.push(@llm.Run(@llm.TextRun(2L, 1, [], ["injected"])))

  match session.snapshot_events()[0].data {
    @session.AssistantMessage(logged) => assert_eq(logged.stream.length(), 1)
    _ => fail("expected the appended assistant/message")
  }
}

///|
test "snapshots append surface metadata: mutating sourceEventSeqs cannot reach the log (index.ts:733)" {
  let session = detached_session("append-metadata-snapshot")
  let source = append_user(session, "u1", "source")
  let references : Array[@session.SessionSeq] = [source.seq]
  let _ = appended(
    session,
    @session.UserMessage(plugin_message("m2", "derived", "test")),
    surface_op=@session.Append,
    source_event_seqs=references,
  )

  references.push(seq(0))

  match session.snapshot_events()[1].source_event_seqs {
    Some(logged) => assert_eq(logged, [source.seq])
    None => fail("expected the logged sourceEventSeqs")
  }
}
