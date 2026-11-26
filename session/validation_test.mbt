// Blackbox tests for header construction, log validation, and the inherited
// marker rule.
// Behavior cases mirror `packages/core/session/tests/session-log.spec.ts`.
//
// Deviations forced by the port, declared here once:
// - `validateSessionLog` constructs and discards a `Session` (see
//   `validation.mbt`), so the spec's "without constructing one" wording has no
//   observable form; every case asserts the accept/reject result the spec
//   asserts, and the borrowed-input case asserts the caller's arrays are
//   unchanged.
// - No `Object.freeze`: the spec's frozen-header assertions have no port; the
//   port asserts the adopted-header rules through their observable form.
// - `SessionHeader` is typed, so the spec's header-shape rejections that need
//   untyped JSON (`missing event type`, exotic prototypes) have no producer;
//   the value-level rejections it keeps are covered.

///|
/// The full creation metadata block, the shape `buildSessionHeader` folds.
fn header_meta(
  is_seeded? : Bool,
  cwd? : String,
  parent? : String,
  created_at? : Int64,
) -> @session.SessionMetaOptions {
  {
    cwd,
    parent_session: match parent {
      Some(parent) => Some(@session.session_id(parent))
      None => None
    },
    created_at,
    is_seeded,
    origin: None,
    delegation_depth: None,
    agent_preset: None,
  }
}

///|
test "stamps the format version, the current time, and an unseeded flag by default (session-log.spec.ts:166)" {
  let header = @session.build_session_header(
    @session.session_id("checked-log"),
    clock=test_clock(),
  )
  assert_eq(header.version, @session.SESSION_FORMAT_VERSION)
  assert_eq(header.id, @session.session_id("checked-log"))
  assert_eq(header.created_at, fixture_time)
  assert_false(header.is_seeded)
  assert_eq(header.cwd, None)
  assert_eq(header.parent_session, None)
  assert_eq(header.origin, None)
  assert_eq(header.delegation_depth, None)
  assert_eq(header.agent_preset, None)
}

///|
test "copies every supplied field and omits the absent ones (session-log.spec.ts:173)" {
  let header = @session.build_session_header(
    @session.session_id("checked-log"),
    meta=header_meta(
      is_seeded=true,
      cwd="/work",
      parent="parent",
      created_at=5L,
    ),
    clock=test_clock(),
  )
  assert_eq(header.cwd, Some("/work"))
  assert_eq(header.parent_session, Some(@session.session_id("parent")))
  assert_eq(header.created_at, 5L)
  assert_true(header.is_seeded)
}

///|
test "produces a header that Session construction accepts (session-log.spec.ts:181)" {
  let header = @session.build_session_header(
    @session.session_id("checked-log"),
    meta=header_meta(cwd="/work", created_at=5L),
    clock=test_clock(),
  )
  let session = @session.Session::create(
    @session.session_id("checked-log"),
    header~,
    clock=test_clock(),
  )
  assert_eq(session.header, header)
}

///|
test "rejects the same invalid logs as construction in every event state (session-log.spec.ts:46)" {
  let id = @session.session_id("checked-log")
  let base = @session.build_session_header(id, clock=test_clock())
  let seeded = @session.build_session_header(
    id,
    meta=header_meta(is_seeded=true),
    clock=test_clock(),
  )
  let invalid = [
    (
      { ..base, created_at: -1L, },
      [turn_start_at(0, 1, fixture_time)],
      offset(0),
      "session header createdAt must be a non-negative safe integer",
    ),
    (
      { ..base, cwd: Some("relative"), },
      [turn_start_at(0, 1, fixture_time)],
      offset(0),
      "session header cwd must be an absolute path, got \"relative\"",
    ),
    (
      base,
      [turn_start_at(2, 1, fixture_time)],
      offset(0),
      "seed event at index 0 has seq 2 (expected 0); seed must be contiguous from 0",
    ),
    (base, [], offset(1), "unseeded session inherited event count must be 0"),
    (
      seeded,
      [turn_start_at(0, 1, fixture_time)],
      offset(2),
      "session inherited event count exceeds its event log",
    ),
    (
      seeded,
      [
        event(0, @session.SessionEndSeed({ inherited: true, })),
        event(1, @session.SessionEndSeed({ inherited: true, })),
      ],
      offset(0),
      "session inherited event count must identify the final inherited marker",
    ),
  ]
  for entry in invalid {
    let (header, events, cut, match_text) = entry
    for mode in [None, Some(@session.Detached), Some(@session.SharedFrozen)] {
      let message = rejection(() => {
        @session.validate_session_log(
          header,
          events~,
          inherited_event_count=cut,
          event_state?=mode,
        )
      })
      assert_true(message.contains(match_text))
    }
  }
}

///|
test "accepts the valid logs construction accepts (session-log.spec.ts:84)" {
  let id = @session.session_id("checked-log")
  let base = @session.build_session_header(id, clock=test_clock())
  let seeded = @session.build_session_header(
    id,
    meta=header_meta(is_seeded=true),
    clock=test_clock(),
  )
  let valid = [
    (base, [turn_start_at(0, 1, fixture_time)], offset(0)),
    (seeded, [turn_start_at(0, 1, fixture_time)], offset(1)),
    (
      seeded,
      [
        turn_start_at(0, 1, fixture_time),
        event(1, @session.SessionEndSeed({ inherited: true, })),
      ],
      offset(1),
    ),
  ]
  for entry in valid {
    let (header, events, cut) = entry
    for mode in [None, Some(@session.Detached), Some(@session.SharedFrozen)] {
      @session.validate_session_log(
        header,
        events~,
        inherited_event_count=cut,
        event_state?=mode,
      )
    }
  }
}

///|
test "checks events before the header without an event state and the header first with one (session-log.spec.ts:104)" {
  let header = {
    ..@session.build_session_header(
      @session.session_id("checked-log"),
      clock=test_clock(),
    ),
    created_at: -1L,
  }
  let events = [turn_start_at(2, 1, fixture_time)]
  let snapshot_message = rejection(() => {
    @session.validate_session_log(
      header,
      events~,
      inherited_event_count=offset(0),
    )
  })
  assert_true(snapshot_message.contains("seed event at index 0 has seq 2"))
  let restored_message = rejection(() => {
    @session.validate_session_log(
      header,
      events~,
      inherited_event_count=offset(0),
      event_state=@session.Detached,
    )
  })
  assert_true(restored_message.contains("session header createdAt"))
}

///|
test "requires an explicit seed and cut for a seeded header (session-log.spec.ts:121)" {
  let header = @session.build_session_header(
    @session.session_id("checked-log"),
    meta=header_meta(is_seeded=true),
    clock=test_clock(),
  )
  assert_true(
    rejection(() => @session.validate_session_log(header)).contains(
      "seeded session requires an explicit constructor seed",
    ),
  )
  assert_true(
    rejection(() => @session.validate_session_log(header, events=[])).contains(
      "seeded session requires an inherited event count",
    ),
  )
  assert_true(
    rejection(() => {
      @session.validate_session_log(
        header,
        events=[
          turn_start_at(0, 1, fixture_time),
          turn_start_at(1, 1, fixture_time),
        ],
        inherited_event_count=offset(1),
      )
    }).contains(
      "seeded session constructor seed must equal its inherited prefix or mark its inherited cut",
    ),
  )
}

///|
test "leaves borrowed inputs unchanged where construction appends an inherited marker (session-log.spec.ts:139)" {
  let id = @session.session_id("checked-log")
  let header = @session.build_session_header(
    id,
    meta=header_meta(is_seeded=true),
    clock=test_clock(),
  )
  let events = [turn_start_at(0, 1, fixture_time)]
  @session.validate_session_log(
    header,
    events~,
    inherited_event_count=offset(1),
  )
  assert_eq(events.length(), 1)
  let session = @session.Session::create(
    id,
    seed=events,
    header~,
    inherited_event_count=offset(1),
    clock=test_clock(),
  )
  let log = session.snapshot_events()
  assert_eq(log.length(), 2)
  let marked = match log[1].data {
    SessionEndSeed(data) => data.inherited
    _ => false
  }
  assert_true(marked)
}

///|
test "interprets plugin-owned message events through the supplied projections (session-log.spec.ts:155)" {
  let header = @session.build_session_header(
    @session.session_id("checked-log"),
    clock=test_clock(),
  )
  let events = [
    event(
      0,
      @session.UserMessage(user_message("u1", "hello")),
      op=@session.Append,
    ),
    project_event(1, 0, "reject"),
  ]
  @session.validate_session_log(header, events~)
  let message = rejection(() => {
    @session.validate_session_log(
      header,
      events~,
      projections=projection_list(),
    )
  })
  assert_eq(message, "invalid seed event at index 1: rejected decision")
}

///|
test "requires a marker only for a seeded header whose cut does not hold it (session-log.spec.ts:195)" {
  let seeded = @session.build_session_header(
    @session.session_id("checked-log"),
    meta=header_meta(is_seeded=true),
    clock=test_clock(),
  )
  let unseeded = @session.build_session_header(
    @session.session_id("checked-log"),
    clock=test_clock(),
  )
  assert_true(
    @session.needs_inherited_seed_marker(
      seeded,
      [turn_start_at(0, 1, fixture_time)],
      offset(1),
    ),
  )
  assert_false(
    @session.needs_inherited_seed_marker(
      seeded,
      [
        turn_start_at(0, 1, fixture_time),
        event(1, @session.SessionEndSeed({ inherited: true, })),
      ],
      offset(1),
    ),
  )
  assert_false(
    @session.needs_inherited_seed_marker(
      unseeded,
      [turn_start_at(0, 1, fixture_time)],
      offset(0),
    ),
  )
}

///|
test "ignores an ancestor marker earlier in the prefix (session-log.spec.ts:207)" {
  let seeded = @session.build_session_header(
    @session.session_id("checked-log"),
    meta=header_meta(is_seeded=true),
    clock=test_clock(),
  )
  assert_true(
    @session.needs_inherited_seed_marker(
      seeded,
      [
        event(0, @session.SessionEndSeed({ inherited: true, })),
        turn_start_at(1, 1, fixture_time),
      ],
      offset(2),
    ),
  )
}

///|
test "ignores an untagged seed marker at the cut (session-log.spec.ts:213)" {
  let seeded = @session.build_session_header(
    @session.session_id("checked-log"),
    meta=header_meta(is_seeded=true),
    clock=test_clock(),
  )
  assert_true(
    @session.needs_inherited_seed_marker(
      seeded,
      [
        turn_start_at(0, 1, fixture_time),
        event(1, @session.SessionEndSeed({ inherited: false, })),
      ],
      offset(1),
    ),
  )
}
