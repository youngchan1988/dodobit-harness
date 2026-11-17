// Blackbox tests for store-owned write membership: a Session enters the store
// through `prepare` / `enter` / `announce`, writes are disabled until the
// creation announcement completes, and a removed Session stays read-only.
// Behavior cases mirror `packages/core/session/tests/store-membership.spec.ts`
// (225 lines) and the revoked-write half of `session.spec.ts:1513`.
//
// Deviations forced by the port, all from `session.mbt`'s file header:
// - No promises or `ctx.fiber`. The spec's `await leave()` is the explicit
//   detach capability the port's `enter` returns; the fiber-disposal case at
//   `:110` is that same detach.
// - No `Object.isFrozen`. The spec's freeze assertions have no counterpart
//   (see `session.mbt`), and `snapshotEvents()` returns fresh copies rather
//   than one cached frozen array, so the "held array does not grow" assertions
//   compare contents.
// - The spec's payload-getter cases (`:77`, `:96`) have no constructible
//   counterpart: a typed `SessionEventData` / `Json` payload is a value with
//   no getter to read twice, detach through, or adopt a Session through. The
//   membership-before-payload rule they prove is still ported below (every
//   disabled write rejects before touching the payload).

///|
/// Append one event (`plugin: false`) or one plugin record (`plugin: true`),
/// the two write paths the spec parameterizes over.
fn append_member(
  session : @session.Session,
  plugin : Bool,
) -> Unit raise @session.SessionError {
  if plugin {
    let _ = @session.append_plugin_record(
      session,
      "plugin:test/store-membership",
      Json::object({ "value": Json::number(1.0) }),
    )
  } else {
    let _ = session.append(@session.TurnStart({ turn: 1, }))
  }
}

///|
test "keeps independent writes local and adopts history without replaying notifications (store-membership.spec.ts:21)" {
  for plugin in [false, true] {
    let store = test_store()
    let session = detached_session("independent-\{plugin}")
    let observed : Array[@session.SessionEvent] = []
    let mut created_history : Array[@session.SessionEvent] = []
    let mut created_error = ""
    let mut disposed_error = ""
    store.on_event((_session, event) => observed.push(event))
    store.on_created(created => {
      created_history = created.snapshot_events()
      created_error = rejection(() => append_member(created, plugin))
    })
    store.on_disposed(disposed => {
      disposed_error = rejection(() => append_member(disposed, plugin))
    })

    // An independent Session writes locally; the store's listeners hear
    // nothing.
    append_member(session, plugin)
    let history = session.snapshot_events()
    assert_eq(history.length(), 1)
    assert_eq(observed.length(), 0)

    let leave = store.enter(session)
    assert_eq(
      rejection(() => append_member(session, plugin)),
      "session \"independent-\{plugin}\" cannot append before session/created completes",
    )
    store.announce(session)
    assert_eq(
      created_error,
      "session \"independent-\{plugin}\" cannot append before session/created completes",
    )
    // The announcement adopts the existing history without replaying it.
    assert_eq(created_history, history)
    assert_eq(observed.length(), 0)

    append_member(session, plugin)
    assert_eq(history.length(), 1)
    assert_eq(observed, session.snapshot_events(from=offset(1)))

    leave()
    assert_true(disposed_error.contains("cannot append outside a SessionStore"))
    assert_eq(
      rejection(() => append_member(session, plugin)),
      "session \"independent-\{plugin}\" cannot append outside a SessionStore",
    )
    assert_eq(session.seq().value, 2)
  }
}

///|
test "allows writes only after creation announcement and before removal (store-membership.spec.ts:48)" {
  for plugin in [false, true] {
    let store = test_store()
    let session = store.prepare(id=@session.session_id("membership-\{plugin}"))
    let observed : Array[@session.SessionEvent] = []
    let mut dispatching_error = ""
    let mut dispatching_snapshot : Array[@session.SessionEvent] = []
    store.on_event((_session, event) => observed.push(event))
    let empty = session.snapshot_events()

    // Prepared but unentered: store-owned and read-only.
    assert_eq(
      rejection(() => append_member(session, plugin)),
      "session \"membership-\{plugin}\" cannot append outside a SessionStore",
    )
    assert_eq(session.snapshot_events(), empty)
    assert_eq(observed.length(), 0)

    let leave = store.enter(session)
    assert_eq(
      rejection(() => append_member(session, plugin)),
      "session \"membership-\{plugin}\" cannot append before session/created completes",
    )
    store.on_created(created => {
      if !physical_equal(created, session) {
        return
      }
      dispatching_error = rejection(() => append_member(session, plugin))
      dispatching_snapshot = session.snapshot_events()
    })
    store.announce(session)
    assert_eq(
      dispatching_error,
      "session \"membership-\{plugin}\" cannot append before session/created completes",
    )
    assert_eq(dispatching_snapshot, empty)

    append_member(session, plugin)
    let committed = session.snapshot_events()
    assert_eq(committed.length(), 1)
    assert_eq(observed, committed)

    leave()
    // A same-id replacement starts empty; the removed instance keeps its
    // history and stays read-only.
    let replacement = store.create(id=session.id())
    match store.get(session.id()) {
      Some(found) => assert_true(physical_equal(found, replacement))
      None => fail("the replacement was not registered")
    }
    assert_eq(
      rejection(() => append_member(session, plugin)),
      "session \"membership-\{plugin}\" cannot append outside a SessionStore",
    )
    assert_eq(session.snapshot_events(), committed)
    assert_eq(replacement.seq().value, 0)
    assert_eq(observed, committed)
  }
}

///|
test "keeps writes disabled after a failed announcement (store-membership.spec.ts:84)" {
  let store = test_store()
  let session = store.prepare(id=@session.session_id("failed-announcement"))
  let _leave = store.enter(session)
  store.on_created(_session => {
    raise @session.Rejected("creation observer failed")
  })
  assert_eq(
    rejection(() => store.announce(session)),
    "creation observer failed",
  )
  assert_eq(
    rejection(() => append_member(session, false)),
    "session \"failed-announcement\" cannot append before session/created completes",
  )
  assert_eq(
    rejection(() => store.announce(session)),
    "session \"failed-announcement\" was already announced",
  )
  assert_eq(session.seq().value, 0)
}

///|
test "appends to independent constructor, restore, and fork history without publication (store-membership.spec.ts:110)" {
  let store = test_store()
  let observed : Array[@session.SessionEvent] = []
  store.on_event((_session, event) => observed.push(event))

  let seed : Array[@session.SessionEvent] = [
    event(0, @session.TurnStart({ turn: 1, }), time=1L),
  ]
  let id = @session.session_id("history")
  let created = @session.Session::create(id, seed~, clock=test_clock())
  let restored = @session.Session::from_restore(
    id,
    seed,
    created.header,
    offset(0),
    @session.SharedFrozen,
    clock=test_clock(),
  )
  let child_id = @session.session_id("child")
  let forked = @session.Session::create(
    child_id,
    seed~,
    header={
      ..created.header,
      id: child_id,
      parent_session: Some(id),
      is_seeded: true,
    },
    inherited_event_count=offset(1),
    clock=test_clock(),
  )

  for session in [created, restored, forked] {
    let history = session.snapshot_events()
    assert_eq(history.length(), 2)
    assert_eq(history[0], seed[0])
    match history[1].data {
      @session.SessionEndSeed(data) =>
        // Only the seeded child's marker is the inherited cut.
        assert_eq(data.inherited, session.id() == child_id)
      _ => fail("expected a session/end-seed marker")
    }
    let _ = session.append(
      @session.TurnEnd({ turn: 1, reason: @session.Completed, }),
    )
    assert_eq(history.length(), 2)
    assert_eq(session.seq().value, 3)
  }
  assert_eq(observed.length(), 0)
}

///|
test "keeps prepared restored history read-only (store-membership.spec.ts:154)" {
  for event_state in [@session.Detached, @session.SharedFrozen] {
    let source = detached_session(
      "restored-\{event_state == @session.Detached}",
    )
    let _ = source.append(@session.TurnStart({ turn: 1, }))
    let store = test_store()
    let session = store.prepare(
      id=source.id(),
      options=@session.Restored(@session.RestoredSessionOptions::{
        seed: source.snapshot_events(),
        meta: source.header,
        inherited_event_count: source.inherited_event_count,
        event_state,
      }),
    )
    let history = session.snapshot_events()
    assert_eq(
      rejection(() => {
        let _ = session.append(
          @session.TurnEnd({ turn: 1, reason: @session.Completed, }),
        )
      }),
      "session \"\{source.id().value}\" cannot append outside a SessionStore",
    )
    assert_eq(session.snapshot_events(), history)
  }
}

///|
test "revokes writes when the owning lifecycle releases a session (store-membership.spec.ts:183)" {
  let store = test_store()
  let session = store.prepare(id=@session.session_id("owned"))
  let detach = store.enter(session)
  store.announce(session)
  let _ = session.append(@session.TurnStart({ turn: 1, }))

  detach()
  assert_eq(
    rejection(() => {
      let _ = session.append(
        @session.TurnEnd({ turn: 1, reason: @session.Completed, }),
      )
    }),
    "session \"owned\" cannot append outside a SessionStore",
  )
  assert_eq(session.seq().value, 1)
}
