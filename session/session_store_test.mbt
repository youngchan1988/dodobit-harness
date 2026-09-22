// Blackbox tests for `SessionStore`: the lifecycle (`create` / `prepare` /
// `enter` / `announce` / `detach` / `flush`), the publication hooks, and the
// message-projection registry.
// Behavior cases mirror `packages/core/session/tests/session.spec.ts` (the
// `SessionStore` describe) and `packages/core/session/tests/scoped.spec.ts`
// (the `sessions.flush()` describe).
//
// Deviations forced by the port, all from `session.mbt`'s file header:
// - No Cordis. `ctx.on(name, listener)` becomes `on_created` / `on_event` /
//   `on_disposed` / `on_flush`; `ctx.logger.warn` becomes `set_warning_sink`.
//   The scope-carrier cases of `scoped.spec.ts` (:30, :52, :64) test
//   scope-filtered dispatch, which this branch has no scope package for, and
//   are not ported.
// - No promises. The async half of listener containment (`session.spec.ts:1531`
//   second warning, `:1712`, `:1732`) has no producer, and the warning text
//   carries the bare message rather than `String(Error)`'s "Error: " prefix.
// - No `internal/dispatch` instrumentation hook, so the cases that drive
//   detach and veto through it (`:1564`, `:1605`, `:1644`, `:1683`) have no
//   ported counterpart; the ordering they pin is ported where a public hook
//   can drive it.
// - No `Session.effect` fiber ownership, so `:1386` (`rolls back create when
//   its owner unloads`) and `:1481` (`detaches sessions when the creating fiber
//   is disposed`) test container teardown that the port's explicit `detach`
//   capability replaces.

///|
/// The session ids a store currently holds, in creation order — the comparable
/// projection of the spec's `ctx.sessions.list()` assertions, which compare
/// session VALUES the port cannot order or print.
fn live_ids(store : @session.SessionStore) -> Array[String] {
  store.list().map(fn(session) { session.id().value })
}

///|
/// A store plus the warnings its contained listener failures produced.
fn store_with_warnings() -> (@session.SessionStore, Array[String]) {
  let store = test_store()
  let warnings : Array[String] = []
  store.set_warning_sink(warning => warnings.push(warning))
  (store, warnings)
}

///|
test "creates sessions and emits session/created and session/event (session.spec.ts:1239)" {
  let store = test_store()
  let created : Array[@session.Session] = []
  let events : Array[@session.SessionEvent] = []
  store.on_created(session => created.push(session))
  store.on_event((_session, event) => events.push(event))

  let session = store.create()
  assert_eq(created.length(), 1)
  assert_true(physical_equal(created[0], session))

  let _ = appended(session, @session.TurnStart({ turn: 1, }))
  let _ = append_user(session, "u1", "x")
  assert_eq(events.length(), 2)
  assert_eq(events[1].event_type(), "user/message")

  assert_true(store.get(session.id()) is Some(_))
  assert_eq(live_ids(store), [session.id().value])
}

///|
test "rejects duplicate ids and supports seeding (session.spec.ts:1267)" {
  let store = test_store()
  let a = create_session(store, "fixed")
  assert_true(
    rejection(() => {
      let _ = create_session(store, "fixed")
    }).contains("already exists"),
  )

  let _ = appended(a, @session.TurnStart({ turn: 1, }))
  let _ = append_user(a, "u1", "q")
  let forked = store.create(
    id=@session.session_id("fork"),
    options=@session.Created({
      seed: Some(a.snapshot_events()),
      inherited_event_count: None,
      meta: None,
    }),
  )
  assert_eq(forked.derive_messages(), a.derive_messages())
}

///|
test "enter() rejects a stale prepared session whose id is already live (session.spec.ts:1281)" {
  // A stale prepared object must not replace the live same-id entry; its later
  // detach would otherwise remove the wrong session.
  let store = test_store()
  let stale = store.prepare(id=@session.session_id("racy"))
  let live = create_session(store, "racy")
  assert_true(
    rejection(() => {
      let _ = store.enter(stale)
    }).contains("already exists"),
  )
  // The live session is intact and still the store entry.
  match store.get(@session.session_id("racy")) {
    Some(found) => assert_true(physical_equal(found, live))
    None => fail("the live session was removed")
  }
}

///|
test "prepare() + enter() + announce() register a session and emit session/created (session.spec.ts:1293)" {
  let store = test_store()
  let created : Array[@session.Session] = []
  store.on_created(session => created.push(session))

  let session = store.prepare(id=@session.session_id("lifecycle"))
  // prepare alone does NOT enter the store.
  assert_true(store.get(@session.session_id("lifecycle")) is None)
  let detach = store.enter(session)
  assert_true(store.get(@session.session_id("lifecycle")) is Some(_))
  // enter does NOT announce.
  assert_eq(created.length(), 0)
  store.announce(session)
  assert_eq(created.length(), 1)
  // The detach capability removes the entry + stops notification; it is
  // idempotent and cannot disturb a later same-id lifecycle.
  detach()
  detach()
  assert_true(store.get(@session.session_id("lifecycle")) is None)
}

///|
test "prevents simultaneous attachment of one session object to two stores (session.spec.ts:1314)" {
  let first = test_store()
  let second = test_store()
  let session = detached_session("owned-key")
  let detach_first = first.enter(session)

  assert_true(
    rejection(() => {
      let _ = second.enter(session)
    }).contains("already attached to a store"),
  )
  assert_eq(first.get(@session.session_id("owned-key")) is Some(_), true)

  detach_first()
  assert_true(first.get(@session.session_id("owned-key")) is None)
  let detach_second = second.enter(session)
  assert_eq(second.get(@session.session_id("owned-key")) is Some(_), true)
  detach_second()
}

///|
test "rejects direct and reentrant repeat announcements to preserve one lifecycle pair (session.spec.ts:1333)" {
  let store = test_store()
  let mut created = 0
  let mut disposed = 0
  let mut reentrant_error = ""
  store.on_created(session => {
    created = created + 1
    store.announce(session) catch {
      error => reentrant_error = error.message()
    }
  })
  store.on_disposed(_session => disposed = disposed + 1)

  let session = store.prepare(id=@session.session_id("once"))
  let detach = store.enter(session)
  store.announce(session)
  assert_true(reentrant_error.contains("already announced"))
  assert_true(
    rejection(() => store.announce(session)).contains("already announced"),
  )
  detach()
  assert_eq(created, 1)
  assert_eq(disposed, 1)
}

///|
test "defers a reentrant detach until the creation dispatch unwinds (session.spec.ts:1358)" {
  let store = test_store()
  let order : Array[String] = []
  let session = store.prepare(id=@session.session_id("reentrant-detach"))
  let detach = store.enter(session)

  store.on_created(created => {
    order.push("created:first")
    detach()
    // The entry is still live inside the dispatch: the detach was deferred.
    order.push(
      if store.get(created.id()) is Some(_) {
        "live"
      } else {
        "detached"
      },
    )
  })
  store.on_created(created => {
    order.push("created:second")
    order.push(
      if store.get(created.id()) is Some(_) {
        "live"
      } else {
        "detached"
      },
    )
  })
  store.on_disposed(disposed => {
    order.push("disposed")
    order.push(
      if store.get(disposed.id()) is Some(_) {
        "live"
      } else {
        "detached"
      },
    )
  })

  store.announce(session)

  assert_eq(order, [
    "created:first", "live", "created:second", "live", "disposed", "detached",
  ])
  assert_true(store.get(session.id()) is None)
  detach()
}

///|
test "defers a detach requested during append publication (session.spec.ts:1683)" {
  let store = test_store()
  let order : Array[String] = []
  let session = store.prepare(id=@session.session_id("detach-during-append"))
  let detach = store.enter(session)
  store.on_event((observed, _event) => {
    order.push(
      if store.get(observed.id()) is Some(_) {
        "observe:live"
      } else {
        "observe:detached"
      },
    )
    // The listener detaches while the publication is still unwinding: the
    // entry and its hooks must stay live for the rest of this append.
    detach()
  })
  store.on_disposed(disposed => {
    order.push(
      if store.get(disposed.id()) is Some(_) {
        "dispose:live"
      } else {
        "dispose:detached"
      },
    )
  })
  store.announce(session)

  let appended_event = appended(session, @session.TurnStart({ turn: 1, }))
  assert_eq(session.snapshot_events(), [appended_event])
  assert_eq(order, ["observe:live", "dispose:detached"])
  assert_true(store.get(session.id()) is None)
}

///|
test "synthesizes a minimal current-version header for a bare-created session (session.spec.ts:1401)" {
  let store = test_store()
  let session = create_session(store, "plain")
  assert_eq(session.header.version, @session.SESSION_FORMAT_VERSION)
  assert_eq(session.header.id, @session.session_id("plain"))
  assert_eq(session.header.is_seeded, false)
  assert_eq(session.header.created_at, fixture_time)
  assert_eq(session.header.cwd, None)
  assert_eq(session.header.parent_session, None)
}

///|
test "attaches cwd, lineage, origin, and delegation depth from meta to the header (session.spec.ts:1411, :1426)" {
  let store = test_store()
  let child = create_session(
    store,
    "child",
    cwd="/work/project",
    parent="parent",
  )
  assert_eq(child.header.version, @session.SESSION_FORMAT_VERSION)
  assert_eq(child.header.cwd, Some("/work/project"))
  assert_eq(child.header.parent_session, Some(@session.session_id("parent")))
  assert_eq(child.header.is_seeded, false)

  let delegated = create_session(
    store,
    "delegated-child",
    parent="parent",
    origin=@session.Subagent,
    delegation_depth=2,
  )
  assert_eq(
    delegated.header.parent_session,
    Some(@session.session_id("parent")),
  )
  assert_eq(delegated.header.origin, Some(@session.Subagent))
  assert_eq(delegated.header.delegation_depth, Some(2))
}

///|
test "rejects invalid scalar session metadata (session.spec.ts:1440)" {
  let store = test_store()
  let base : @session.SessionMetaOptions = {
    cwd: None,
    parent_session: None,
    created_at: None,
    is_seeded: None,
    origin: None,
    delegation_depth: None,
    agent_preset: None,
  }
  // `parentSession: 1n`, `isSeeded: 'yes'`, `agentPreset: 1` and
  // `origin: 'fork'` are type-level in the port and have no producer; the
  // value-level rejections below are the reachable half of the spec's table.
  let cases : Array[(@session.SessionMetaOptions, String)] = [
    ({ ..base, cwd: Some("relative/path"), }, "cwd must be an absolute path"),
    (
      { ..base, created_at: Some(-1L), },
      "createdAt must be a non-negative safe integer",
    ),
    (
      { ..base, delegation_depth: Some(-1), },
      "delegationDepth must be a non-negative safe integer",
    ),
    (
      { ..base, is_seeded: Some(true), },
      "seeded session requires an explicit constructor seed",
    ),
  ]
  for index, (meta, expected) in cases {
    let message = rejection(() => {
      let _ = store.prepare(
        id=@session.session_id("bad-meta-\{index}"),
        options=@session.Created({
          seed: None,
          inherited_event_count: None,
          meta: Some(meta),
        }),
      )
    })
    assert_true(message.contains(expected), msg="\{index}: \{message}")
  }
  let _ = base
}

///|
test "rejects a non-absolute meta.cwd without registering the session (session.spec.ts:1466)" {
  let store = test_store()
  assert_true(
    rejection(() => {
      let _ = create_session(store, "rel", cwd="relative/path")
    }).contains("cwd must be an absolute path"),
  )
  assert_true(store.get(@session.session_id("rel")) is None)
}

///|
test "pairs a partial session/created announcement with disposal during rollback (session.spec.ts:1502)" {
  let store = test_store()
  let mut threw = false
  let disposed : Array[String] = []
  store.on_disposed(session => disposed.push(session.id().value))
  store.on_created(_session => {
    if !threw {
      threw = true
      raise @session.Rejected("boom created listener")
    }
  })

  // The throwing listener must roll the store entry back, not leak it.
  assert_eq(
    rejection(() => {
      let _ = create_session(store, "fixed")
    }),
    "boom created listener",
  )
  assert_true(store.get(@session.session_id("fixed")) is None)
  assert_eq(disposed, ["fixed"])

  // A subsequent create of the SAME id succeeds (the already-exists check is
  // not wedged) and its publication hooks are correctly wired.
  let events : Array[@session.SessionEvent] = []
  store.on_event((_session, event) => events.push(event))
  let session = create_session(store, "fixed")
  assert_true(store.get(@session.session_id("fixed")) is Some(_))
  let _ = appended(session, @session.TurnStart({ turn: 1, }))
  let _ = append_user(session, "u1", "hi")
  assert_eq(events[events.length() - 1].event_type(), "user/message")
}

///|
test "contains session/event observer failures after the append commit point (session.spec.ts:1531)" {
  let probe = store_with_warnings()
  let store = probe.0
  let warnings = probe.1
  let session = create_session(store, "contained-event")
  let heard : Array[@session.SessionEvent] = []
  let mut committed_before_notify = false
  store.on_event((observed, event) => {
    committed_before_notify = match observed.event_at(event.seq) {
      Some(logged) => physical_equal(logged, event)
      None => false
    }
    raise @session.Rejected("sync event observer")
  })
  store.on_event((_observed, event) => heard.push(event))

  let appended_event = appended(session, @session.TurnStart({ turn: 1, }))
  assert_true(committed_before_notify)
  assert_eq(session.snapshot_events(), [appended_event])
  // A failing observer does not starve the one after it.
  assert_eq(heard, [appended_event])
  assert_eq(warnings, [
    "session \"contained-event\": session/event listener threw: sync event observer",
  ])
}

///|
test "contains a reentrant observer append without reordering later observers (session.spec.ts:1661)" {
  let probe = store_with_warnings()
  let store = probe.0
  let warnings = probe.1
  let session = create_session(store, "reentrant-observer")
  let heard : Array[@session.SessionEvent] = []
  store.on_event((observed, _event) => {
    let _ = observed.append(
      @session.RequestContextRecord({
        provider: "mock",
        model: "mock",
        context_window: None,
        system_prompt_update: None,
      }),
    )
  })
  store.on_event((_observed, event) => heard.push(event))

  let appended_event = appended(session, @session.TurnStart({ turn: 1, }))
  assert_eq(session.snapshot_events(), [appended_event])
  assert_eq(heard, [appended_event])
  assert_eq(warnings, [
    "session \"reentrant-observer\": session/event listener threw: session append cannot reenter while another append is being published",
  ])
}

///|
test "contains synchronous session/disposed listener failures per observer (session.spec.ts:1732)" {
  let probe = store_with_warnings()
  let store = probe.0
  let warnings = probe.1
  let heard : Array[String] = []
  store.on_disposed(_session => raise @session.Rejected("sync disposed"))
  store.on_disposed(session => heard.push(session.id().value))

  let unannounced = store.prepare(id=@session.session_id("never-announced"))
  let detach_unannounced = store.enter(unannounced)
  detach_unannounced()
  assert_eq(heard, [])

  let announced = store.prepare(id=@session.session_id("contained-disposal"))
  let detach = store.enter(announced)
  store.announce(announced)
  detach()
  assert_eq(heard, ["contained-disposal"])
  assert_eq(warnings, [
    "session \"contained-disposal\": session/disposed listener threw: sync disposed",
  ])
}

///|
test "mints session-<n> ids and skips an id that is already taken (docs/subsystems/session.md ctx.sessions)" {
  let store = test_store()
  let first = store.create()
  assert_eq(first.id().value, "session-1")
  let second = store.create()
  assert_eq(second.id().value, "session-2")

  // A caller-created session can occupy the next minted name; the store must
  // skip it rather than collide.
  let _ = create_session(store, "session-3")
  let third = store.create()
  assert_eq(third.id().value, "session-4")
}

///|
test "allows an ordinary flush with no listeners (scoped.spec.ts:83)" {
  let store = test_store()
  let session = store.create()
  assert_eq(store.flush(session), false)
}

///|
test "reports a participating listener after it succeeds (scoped.spec.ts:90)" {
  let store = test_store()
  let session = store.create()
  let flushed : Array[@session.Session] = []
  store.on_flush(current => flushed.push(current))

  assert_eq(store.flush(session), true)
  assert_eq(flushed.length(), 1)
  assert_true(physical_equal(flushed[0], session))
}

///|
test "propagates a failing flush listener to the caller (scoped.spec.ts:122)" {
  let store = test_store()
  store.on_flush(_session => raise @session.Rejected("disk full"))
  let session = store.create()
  assert_eq(
    rejection(() => {
      let _ = store.flush(session)
    }),
    "disk full",
  )
}

///|
test "does not let a synchronous flush failure starve later listeners (scoped.spec.ts:129)" {
  let store = test_store()
  let flushed : Array[@session.Session] = []
  store.on_flush(_session => raise @session.Rejected("disk full"))
  store.on_flush(session => flushed.push(session))
  let session = store.create()

  assert_eq(
    rejection(() => {
      let _ = store.flush(session)
    }),
    "disk full",
  )
  // Every listener ran before the first failure was raised.
  assert_eq(flushed.length(), 1)
}

///|
test "rejects a never-entered session instead of inventing a listener set (scoped.spec.ts:163)" {
  let store = test_store()
  let flushed : Array[@session.Session] = []
  store.on_flush(session => flushed.push(session))

  let prepared = store.prepare()
  assert_true(
    rejection(() => {
      let _ = store.flush(prepared)
    }).contains("is not live"),
  )
  assert_eq(flushed.length(), 0)
}

///|
test "clears a detached session and rejects a stale flush (scoped.spec.ts:175)" {
  let store = test_store()
  let flushed : Array[@session.Session] = []
  store.on_flush(session => flushed.push(session))

  let session = store.prepare()
  let detach = store.enter(session)
  assert_eq(store.flush(session), true)
  assert_eq(flushed.length(), 1)

  detach()
  assert_true(
    rejection(() => {
      let _ = store.flush(session)
    }).contains("is not live"),
  )
  assert_eq(flushed.length(), 1)
}

///|
test "refuses a duplicate message projection and lends the registered one to new sessions (message-projections.spec.ts:62)" {
  let store = test_store()
  let definition = TestProjection::{ }
  let dispose = store.register_message_projection(definition)
  assert_eq(store.message_projections().length(), 1)
  assert_true(
    rejection(() => {
      let _ = store.register_message_projection(TestProjection::{ })
    }).contains("already registered"),
  )

  let session = create_session(store, "live")
  let source = append_user(session, "u1", "original")
  let _ = appended(session, project_event(1, source.seq.value, "changed").data)

  // Fork and restore inherit the same interpreter.
  let child = store.fork(@session.Live(session))
  assert_eq(child.derive_messages()[0].content, [text("changed")])

  let restored = store.prepare(
    id=@session.session_id("restore"),
    options=@session.Restored({
      seed: session.snapshot_events(),
      meta: { ..session.header, id: @session.session_id("restore"), },
      inherited_event_count: session.inherited_event_count,
      event_state: @session.SharedFrozen,
    }),
  )
  assert_eq(restored.derive_messages()[0].content, [text("changed")])

  // Disposing the contribution makes every session that used it refuse
  // further derivation, because the cached messages cannot outlive their
  // interpreter.
  dispose()
  assert_eq(store.message_projections().length(), 0)
  for candidate in [session, child, restored] {
    assert_true(
      rejection(() => {
        let _ = candidate.derive_messages()
      }).contains("was removed or replaced"),
    )
    // The per-event projection refuses for the same reason (the spec asserts
    // this alongside the full derivation).
    assert_true(
      rejection(() => {
        let _ = candidate.derive_event_message(source)
      }).contains("was removed or replaced"),
    )
  }
}

///|
test "rejects a session attached elsewhere when this store holds its id (session.spec.ts:1197)" {
  let first = test_store()
  let second = test_store()
  let stale = detached_session("shared-id")
  // `first` owns an entry for the id; `stale` is attached to `second` instead.
  let _ = create_session(first, "shared-id")
  let detach = second.enter(stale)

  // The lookup finds an entry for `stale`, but it is not THIS store's entry for
  // that id, so the stale session must not be acted on as if it were live here.
  assert_true(
    rejection(() => {
      let _ = first.flush(stale)
    }).contains("is not live"),
  )
  detach()
}

///|
test "uses a default clock and a discarding warning sink when none is injected (index.ts:150, :416)" {
  // The production defaults: no injected clock, no wired logger.
  let store = @session.SessionStore::new()
  let session = store.create()
  assert_eq(session.header.created_at > 0L, true)

  // A contained observer failure with the default sink is silently swallowed —
  // it must not escape the append.
  store.on_event((_observed, _event) => raise @session.Rejected("swallowed"))
  let appended_event = appended(session, @session.TurnStart({ turn: 1, }))
  assert_eq(session.snapshot_events(), [appended_event])
}

///|
test "raises the FIRST flush failure after every listener ran (scoped.spec.ts:1177)" {
  let store = test_store()
  let ran : Array[String] = []
  store.on_flush(_session => {
    ran.push("first")
    raise @session.Rejected("disk full")
  })
  store.on_flush(_session => {
    ran.push("second")
    raise @session.Rejected("later failure")
  })
  let session = store.create()

  // Both listeners ran; the first registered failure is the one raised.
  assert_eq(
    rejection(() => {
      let _ = store.flush(session)
    }),
    "disk full",
  )
  assert_eq(ran, ["first", "second"])
}

///|
test "rejects a stale session object whose id is live on another instance (session.spec.ts:1197)" {
  let store = test_store()
  let _ = create_session(store, "live-instance")
  let stale = detached_session("live-instance")
  // The attachments map has no entry for this object, so every entry point
  // that needs the live entry rejects instead of acting on the wrong session.
  assert_true(
    rejection(() => {
      let _ = store.flush(stale)
    }).contains("is not live"),
  )
  assert_true(rejection(() => store.announce(stale)).contains("is not live"))
}
