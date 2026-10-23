// Capability-independent tool history folded from committed headers and
// developer messages.
// Behavior cases mirror
// `packages/core/session/tests/tool-history.spec.ts`.
//
// Deviations declared once for this file:
// - `deepFreeze`/`Object.isFrozen` have no counterpart. The port hands out
//   deep copies of the cached snapshot (`tool_history.mbt` header), so the
//   spec's frozen assertions become "a second read is equal and a held
//   snapshot never observes a later update" — the property freeze protects.
// - `projectToolUpdates` takes `Array[RequestMessage]` and a plain tool array
//   (see `llm/types.mbt` `ProjectedToolUpdates`), so a developer `Message`
//   is wrapped as `Durable`.
// - Raw JSON imported-event construction is type-excluded.

///|
fn th_tool(name : String, description : String) -> @llm.ToolSchema {
  { name, description, parameters: Json::object({}), defer_loading: false, }
}

///|
fn th_search() -> @llm.ToolSchema {
  th_tool("search", "Search")
}

///|
fn th_fetch() -> @llm.ToolSchema {
  th_tool("fetch", "Fetch")
}

///|
/// Turn 1, step 1 open with the first header logged.
/// Source: `tool-history.spec.ts:11` `opened`.
fn th_opened(
  tools : Array[@llm.ToolSchema],
) -> @session.Session raise @session.SessionError {
  let session = detached_session("tool-history")
  let _ = appended(session, @session.TurnStart({ turn: 1, }))
  let _ = appended(session, @session.StepStart({ turn: 1, step: 1, }))
  let _ = appended(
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
  session
}

///|
/// Append a later header and return its seq.
/// Source: `tool-history.spec.ts:18` `header`.
fn th_header(
  session : @session.Session,
  tools : Array[@llm.ToolSchema],
  reason? : @session.RequestHeaderReason = @session.Change,
  starts_series? : Bool = false,
) -> @session.SessionSeq raise @session.SessionError {
  let event = appended(
    session,
    @session.RequestHeader({
      header: {
        config: fixture_config(),
        adapter_defaults: None,
        tools: if tools.length() == 0 {
          None
        } else {
          Some(tools)
        },
      },
      reason,
      starts_series,
    }),
  )
  event.seq
}

///|
/// Append one developer message and return it.
/// Source: `tool-history.spec.ts:27` `update`.
fn th_update(
  session : @session.Session,
  blocks : Array[@llm.ContentBlock],
  header_seq? : @session.SessionSeq,
) -> @llm.Message raise @session.SessionError {
  let message = @llm.create_developer_message(
    id=@llm.message_id("dev-\{session.seq().value}"),
    content=blocks,
    source=@llm.Named("test", @llm.Undeclared),
  )
  let _ = session.append(
    @session.DeveloperMessage({ turn: 1, step: 1, message, header_seq, }),
    surface_op=@session.Append,
  )
  message
}

///|
fn th_add(name : String) -> @llm.ContentBlock {
  @llm.ToolAddition(name)
}

///|
fn th_remove(name : String) -> @llm.ContentBlock {
  @llm.ToolRemoval(name)
}

///|
fn th_update_record(
  message_id : @llm.MessageId,
  additions : Array[@llm.ToolSchema],
) -> @llm.ToolHistoryUpdate {
  { message_id, additions, }
}

///|
test "returns active declarations with no updates for an initial header (tool-history.spec.ts:41)" {
  let session = th_opened([th_search()])
  let history = session.tool_history()
  assert_eq(history.tools, [th_search()])
  assert_eq(history.updates, [])
  // The snapshot is immutable to the caller: a second read is equal and a
  // held snapshot never observes a later update.
  assert_eq(session.tool_history(), history)
  let _ = th_header(session, [th_search(), th_fetch()])
  assert_eq(history.updates, [])
  assert_eq(history.tools, [th_search()])
}

///|
test "resolves additions from their referenced header and keeps earlier snapshots unchanged (tool-history.spec.ts:50)" {
  let session = th_opened([th_search()])
  let initial = session.tool_history()
  let header_seq = th_header(session, [th_search(), th_fetch()])
  let added = th_update(session, [th_add("fetch")], header_seq~)
  let after_addition = session.tool_history()
  assert_eq(after_addition, {
    tools: [th_search()],
    updates: [th_update_record(added.id, [th_fetch()])],
  })
  let _ = th_header(session, [th_search()])
  let removed = th_update(session, [
    th_remove("fetch"),
    @llm.Text({ text: "fetch is disabled", }),
  ])
  assert_eq(session.tool_history(), {
    tools: [th_search()],
    updates: [
      th_update_record(added.id, [th_fetch()]),
      th_update_record(removed.id, []),
    ],
  })
  assert_eq(initial, { tools: [th_search()], updates: [], })
  assert_eq(after_addition.updates.length(), 1)
}

///|
test "restarts declarations at an explicit series start (tool-history.spec.ts:67)" {
  // The spec's two `it.each` arms: an explicit `series` reason and a
  // `startsSeries` mark on a changed header.
  for extra in [(@session.Series, false), (@session.Change, true)] {
    let session = th_opened([th_search()])
    let header_seq = th_header(session, [th_search(), th_fetch()])
    let _ = th_update(session, [th_add("fetch")], header_seq~)
    let restart = th_header(
      session,
      [th_search(), th_fetch()],
      reason=extra.0,
      starts_series=extra.1,
    )
    assert_eq(session.tool_history(), {
      tools: [th_search(), th_fetch()],
      updates: [],
    })
    let added = th_update(session, [th_add("fetch")], header_seq=restart)
    assert_eq(session.tool_history(), {
      tools: [th_search(), th_fetch()],
      updates: [th_update_record(added.id, [th_fetch()])],
    })
    let projected = @llm.project_tool_updates(
      [@llm.Durable(added)],
      [th_search(), th_fetch()],
      Some(@llm.InHistory),
      history=Some(session.tool_history()),
    )
    assert_eq(projected.messages, [])
  }
}

///|
test "restarts declarations when a retained name returns with a changed definition (tool-history.spec.ts:83)" {
  let session = th_opened([th_search(), th_fetch()])
  let _ = th_header(session, [th_search()])
  let _ = th_update(session, [th_remove("fetch")])
  let changed = th_tool("fetch", "Fetch v2")
  let header_seq = th_header(session, [th_search(), changed])
  let added = th_update(session, [th_add("fetch")], header_seq~)
  assert_eq(session.tool_history(), {
    tools: [th_search(), changed],
    updates: [th_update_record(added.id, [changed])],
  })
}

///|
test "activates deferred baseline tools through folded history (tool-history.spec.ts:95)" {
  for mode in [@llm.AdditionOnly, @llm.InHistory] {
    let deferred = { ..th_fetch(), defer_loading: true, }
    let tools = [th_search(), deferred]
    let session = th_opened(tools)
    let mut baseline : @session.SessionEvent? = None
    for event in session.snapshot_events() {
      if baseline is None && event.event_type() == "request/header" {
        baseline = Some(event)
      }
    }
    let baseline = baseline.unwrap()
    let added = th_update(
      session,
      [th_add("search"), th_add("fetch")],
      header_seq=baseline.seq,
    )
    let duplicate = th_update(
      session,
      [th_add("fetch")],
      header_seq=baseline.seq,
    )
    let history = session.tool_history()
    assert_eq(history.updates, [
      th_update_record(added.id, [th_search(), deferred]),
      th_update_record(duplicate.id, [deferred]),
    ])
    let projected = @llm.project_tool_updates(
      [@llm.Durable(added), @llm.Durable(duplicate)],
      tools,
      Some(mode),
      history=Some(history),
    )
    assert_eq(projected.tools, tools)
    // The duplicate addition re-offers an already-available tool, so only the
    // first message survives — with its `search` addition dropped.
    assert_eq(projected.messages, [
      @llm.Durable({ ..added, content: [th_add("fetch")], }),
    ])
  }
}

///|
test "continues the series when a retained name is restored unchanged (tool-history.spec.ts:113)" {
  let session = th_opened([th_search(), th_fetch()])
  let _ = th_header(session, [th_search()])
  let removed = th_update(session, [th_remove("fetch")])
  let header_seq = th_header(session, [th_search(), th_fetch()])
  let restored = th_update(session, [th_add("fetch")], header_seq~)
  assert_eq(session.tool_history(), {
    tools: [th_search(), th_fetch()],
    updates: [
      th_update_record(removed.id, []),
      th_update_record(restored.id, [th_fetch()]),
    ],
  })
}

///|
test "falls back to complete active declarations while a header lacks its update record (tool-history.spec.ts:125)" {
  let session = th_opened([th_search()])
  let header_seq = th_header(session, [th_search(), th_fetch()])
  assert_eq(session.tool_history(), {
    tools: [th_search(), th_fetch()],
    updates: [],
  })
  let added = th_update(session, [th_add("fetch")], header_seq~)
  assert_eq(session.tool_history(), {
    tools: [th_search()],
    updates: [th_update_record(added.id, [th_fetch()])],
  })
  let _ = th_header(session, [th_search()])
  assert_eq(session.tool_history(), { tools: [th_search()], updates: [], })
}

///|
test "reconstructs inherited history on restore and continues from live events (tool-history.spec.ts:135)" {
  let session = th_opened([th_search()])
  let header_seq = th_header(session, [th_search(), th_fetch()])
  let _ = th_update(session, [th_add("fetch")], header_seq~)
  let events = session.snapshot_events()
  let restored = @session.Session::from_restore(
    session.id(),
    events,
    session.header,
    offset(0),
    @session.SharedFrozen,
    clock=test_clock(),
  )
  assert_eq(restored.tool_history(), session.tool_history())
  let _ = th_header(restored, [th_search()])
  let removed = th_update(restored, [th_remove("fetch")])
  let restored_history = restored.tool_history()
  assert_eq(
    restored_history.updates[restored_history.updates.length() - 1],
    th_update_record(removed.id, []),
  )
  assert_eq(session.tool_history().updates.length(), 1)
}

///|
test "refuses an addition whose referenced header lacks the definition (tool-history.spec.ts:148)" {
  let projection = @session.ToolHistoryProjection::new()
  // Two headers, neither declaring `fetch`; the developer event references the
  // second and adds it.
  let header_event = fn(
    at : Int,
    reason : @session.RequestHeaderReason,
  ) -> @session.SessionEvent {
    event(
      at,
      @session.RequestHeader({
        header: {
          config: fixture_config(),
          adapter_defaults: None,
          tools: Some([th_search()]),
        },
        reason,
        starts_series: false,
      }),
    )
  }
  let message = @llm.create_developer_message(
    id=@llm.message_id("dev"),
    content=[th_add("fetch")],
    source=@llm.Named("test", @llm.Undeclared),
  )
  let developer = event(
    2,
    @session.DeveloperMessage({
      turn: 1,
      step: 1,
      message,
      header_seq: Some(seq(1)),
    }),
    op=@session.Append,
  )
  projection.apply(header_event(0, @session.Initial))
  projection.apply(header_event(1, @session.Change))
  let rejected = try {
    projection.apply(developer)
    "accepted"
  } catch {
    error => error.message()
  }
  assert_true(rejected.contains("tool history: missing definition for fetch"))
}
