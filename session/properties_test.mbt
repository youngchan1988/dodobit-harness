// Property-shaped tests for the Session event log.
// Behavior cases mirror `packages/core/session/tests/properties.spec.ts`.
//
// Deviation: the spec drives these properties with `fast-check` arbitraries
// over generated logs. MoonBit on this branch has no property-test runner, so
// the port ENUMERATES a covering family of logs instead of sampling. What is
// enumerated, exactly:
//   * each of the FOUR message-producing shapes of `messageEventArb`
//     (`properties.spec.ts:29-71`): user/message, assistant/message,
//     assistant/message carrying usage, and tool/result — the last in both its
//     `isError: false` and `isError: true` forms;
//   * each of the five non-message shapes of `nonMessageEventArb` (`:74-83`);
//   * one log of each family alone, one log repeating a single shape, and one
//     interleaving that preserves each stream's relative order.
// What is NOT enumerated, because there is no runner to vary it: the arbitrary
// text and block count of `textContentArb`, the arbitrary log LENGTH
// (`maxLength: 25`), the arbitrary `toolCallId`, and every interleaving rather
// than the representative one. The `non-message events never affect derived
// history` case compensates for the last of those by placing the whole noise
// family at every position a three-message stream admits.
// The spec's assertions are NOT carried over verbatim. Five ARE asserted
// exactly as `properties.spec.ts` asserts them: `deriveMessages` determinism,
// seq contiguity, replay identity, the idempotent end-seed marker, and
// "non-message events never affect derived history". Two are not:
//   * the closed-enum role membership test (`properties.spec.ts:161`) is
//     replaced by an independent oracle computed from the log
//     (`expected_roles`) plus a concrete role sequence, which is strictly
//     stronger — a dropped, reordered, or re-roled node fails;
//   * the `Object.isFrozen` and mutation-throws assertions in that same case
//     are dropped under the no-`deepFreeze` declaration in `session.mbt`'s
//     file header.

///|
/// One appendable event: a payload plus the surface intent it carries. `None`
/// intent is the non-surface shape. Source: `properties.spec.ts:18`
/// `Appendable`. The spec's `intent` is optional on BOTH families and is what
/// the case forwards verbatim — the port keeps that, because a fixture that
/// synthesized a marker would stop exercising the no-marker path.
struct Appendable {
  data : @session.SessionEventData
  intent : @session.SurfaceOp?
}

///|
/// A surface user message carrying one text block.
fn message_user(value : String) -> Appendable {
  {
    data: @session.UserMessage(user_message("m-\{value}", value)),
    intent: Some(@session.Append),
  }
}

///|
/// A surface assistant message carrying one text block.
fn message_assistant(value : String) -> Appendable {
  {
    data: @session.AssistantMessage({
      turn: 1,
      step: 1,
      message: assistant_message("m-\{value}", value),
      stream: [],
      usage: None,
      interrupted: false,
    }),
    intent: Some(@session.Append),
  }
}

///|
/// A surface assistant message carrying one text block AND a usage record —
/// the spec's third `messageEventArb` branch (`properties.spec.ts:47`), which
/// exists to pin that usage does not change the derivation.
fn message_assistant_with_usage(value : String) -> Appendable {
  {
    data: @session.AssistantMessage({
      turn: 1,
      step: 1,
      message: assistant_message("m-\{value}", value),
      stream: [],
      usage: Some({
        input_tokens: 1,
        output_tokens: 1,
        total_tokens: None,
        cache_read_tokens: None,
        cache_write_tokens: None,
        reasoning_tokens: None,
      }),
      interrupted: false,
    }),
    intent: Some(@session.Append),
  }
}

///|
/// A surface tool result carrying one text block. `is_error` is the spec's
/// arbitrary boolean (`properties.spec.ts:62`), so both values are enumerated.
fn message_tool(value : String, is_error? : Bool = false) -> Appendable {
  {
    data: @session.ToolResult({
      turn: 1,
      step: 1,
      message: tool_result_message("m-\{value}", value, value, is_error),
      error: None,
      meta: None,
    }),
    intent: Some(@session.Append),
  }
}

///|
/// The message-producing family, one per shape.
/// Source: `properties.spec.ts:29` `messageEventArb`.
fn message_family() -> Array[Appendable] {
  [
    message_user("a"),
    message_assistant("b"),
    message_assistant_with_usage("c"),
    message_tool("d"),
    message_tool("e", is_error=true),
  ]
}

///|
/// The trace/replay family that must NOT affect derived history.
/// Source: `properties.spec.ts:74` `nonMessageEventArb`.
fn non_message_family() -> Array[Appendable] {
  [
    { data: @session.TurnStart({ turn: 1, }), intent: None, },
    {
      data: @session.TurnEnd({ turn: 1, reason: @session.Completed, }),
      intent: None,
    },
    { data: @session.StepStart({ turn: 1, step: 1, }), intent: None, },
    { data: @session.StepEnd({ turn: 1, step: 1, }), intent: None, },
    {
      data: @session.AssistantAttempt({
        turn: 1,
        step: 1,
        stream: [@llm.Run(@llm.TextRun(1L, 0, [], ["trace"]))],
      }),
      intent: None,
    },
  ]
}

///|
/// Build a session by replaying one generated log. Source:
/// `properties.spec.ts:89` `build`.
fn build(
  events : Array[Appendable],
) -> @session.Session raise @session.SessionError {
  let session = detached_session("prop-\{events.length()}")
  for event in events {
    // Forward the generated intent verbatim; non-surface events carry none.
    let surface_op = event.intent
    let _ = session.append(event.data, surface_op?)
  }
  session
}

///|
/// A family of logs covering every shape alone, every shape repeated, and the
/// two families interleaved with each stream's relative order preserved.
fn covering_logs() -> Array[Array[Appendable]] {
  let logs : Array[Array[Appendable]] = [
    [],
    message_family(),
    non_message_family(),
  ]
  // A repeated single shape.
  logs.push([message_user("a"), message_user("a"), message_user("a")])
  // An interleaving that preserves each stream's order.
  logs.push([
    non_message_family()[0],
    message_user("a"),
    non_message_family()[2],
    message_user("b"),
    non_message_family()[4],
    message_tool("c"),
    non_message_family()[1],
  ])
  logs
}

///|
test "deriveMessages is deterministic (properties.spec.ts:100)" {
  for events in covering_logs() {
    let session = build(events)
    assert_eq(session.derive_messages(), session.derive_messages())
  }
}

///|
test "seq is strictly monotonic and zero-based contiguous (properties.spec.ts:107)" {
  for events in covering_logs() {
    let session = build(events)
    let logged = session.snapshot_events()
    let mut index = 0
    while index < logged.length() {
      assert_eq(logged[index].seq.value, index)
      index = index + 1
    }
    assert_eq(session.seq().value, events.length())
  }
}

///|
test "replay-from-seed reproduces the derivation identically (properties.spec.ts:115)" {
  for events in covering_logs() {
    let original = build(events)
    let replayed = seeded_session(
      "replay-\{events.length()}",
      original.snapshot_events(),
    )
    assert_eq(replayed.derive_messages(), original.derive_messages())
    // Every explicit replay grows by exactly one log-only boundary.
    assert_eq(
      take(replayed.snapshot_events(), original.seq().value),
      original.snapshot_events(),
    )
    assert_eq(replayed.seq().value, original.seq().value + 1)
  }
}

///|
test "replaying a log that already ends in end-seed adds no further marker (properties.spec.ts:126)" {
  for events in covering_logs() {
    let original = build(events)
    let once = seeded_session("idem-a", original.snapshot_events())
    let twice = seeded_session("idem-b", once.snapshot_events())
    // Lazy resume makes browsing a pickup, so this must not grow per open.
    assert_eq(twice.snapshot_events(), once.snapshot_events())
  }
}

///|
test "non-message events never affect derived history (properties.spec.ts:136)" {
  let messages = message_family()
  let noise = non_message_family()

  // Every interleaving that preserves each stream's relative order: the clean
  // message-only log, and one noise event inserted at each of the four
  // positions a message stream of length 3 admits.
  let clean = build(messages).derive_messages()
  let mut insertion = 0
  while insertion <= messages.length() {
    let interleaved : Array[Appendable] = []
    let mut index = 0
    while index < messages.length() {
      if index == insertion {
        for item in noise {
          interleaved.push(item)
        }
      }
      interleaved.push(messages[index])
      index = index + 1
    }
    if insertion == messages.length() {
      for item in noise {
        interleaved.push(item)
      }
    }
    assert_eq(build(interleaved).derive_messages(), clean)
    insertion = insertion + 1
  }
}

///|
/// The roles a log's derived history must carry, computed from the log itself:
/// one entry per message-producing event, in order, with an empty-content
/// assistant message contributing none. This is the independent oracle the
/// role assertion below compares against — the spec asserts a weaker property
/// (membership in the closed `Role` enum), which a MoonBit `match` already
/// guarantees at compile time.
fn expected_roles(events : Array[Appendable]) -> Array[@llm.Role] {
  let roles : Array[@llm.Role] = []
  for event in events {
    match event.data {
      @session.UserMessage(_) => roles.push(@llm.User)
      @session.AssistantMessage(data) =>
        if data.message.content.length() > 0 {
          roles.push(@llm.Assistant)
        }
      @session.ToolResult(_) => roles.push(@llm.User)
      _ => ()
    }
  }
  roles
}

///|
test "every derived message has the role its event declares (properties.spec.ts:161)" {
  for events in covering_logs() {
    let session = build(events)
    let messages = session.derive_messages()
    let before = session.snapshot_events()
    assert_eq(roles(messages), expected_roles(events))
    assert_eq(messages.length(), expected_roles(events).length())
    // Deriving is a pure read: the log is unchanged.
    assert_eq(session.snapshot_events(), before)
  }
}

///|
test "derives one message per message-producing event, in order (index.ts:841)" {
  // The concrete role sequence for the enumerated message family, so a
  // derivation that dropped, reordered, or re-roled a node fails here rather
  // than passing a closed-enum membership test.
  assert_eq(roles(build(message_family()).derive_messages()), [
    @llm.User,
    @llm.Assistant,
    @llm.Assistant,
    @llm.User,
    @llm.User,
  ])
}
