// Blackbox tests for the adjacent migration planner.
// Behavior cases mirror `packages/session/session-format/tests/chain.spec.ts`
// (302 lines), reduced to the single-edge v3 -> v4 policy this port keeps.

///|
/// One logical header at a chosen version.
fn chain_header(version : Int) -> @session_format.SessionFormatHeader {
  {
    version,
    id: "session-1",
    created_at: 1,
    cwd: None,
    parent_session: None,
    is_seeded: false,
    origin: None,
    delegation_depth: 0,
    agent_preset: None,
  }
}

///|
/// One logical event.
fn chain_event() -> @session_format.SessionFormatEvent {
  {
    type_: "turn/start",
    seq: 0,
    time: 2,
    data: Json::object({ "turn": Json::number(1.0) }),
    ignorable: false,
    source_event_seqs: None,
    surface_op: None,
  }
}

///|
/// An identity stage with a fixed inherited cut.
fn identity_stage(cut : Int?) -> @session_format.SessionFormatStage {
  {
    header_inherited_event_count: cut,
    transform_event: fn(event, context) {
      (context.emit_event)(event)
      Ok(())
    },
    finish: fn(_context) {
      match cut {
        Some(value) => Ok(value)
        None => Ok(0)
      }
    },
  }
}

///|
/// One adjacent edge that converts v3 to v4.
fn test_migration() -> @session_format.SessionFormatMigration {
  {
    name: "@test/v3-to-v4",
    from_version: 3,
    to_version: 4,
    migrate_header: fn(header) { Ok({ ..header, version: 4, }) },
    create_stage: fn(input) {
      Ok(identity_stage(input.source_inherited_event_count))
    },
    validate_target_header: fn(_header) { Ok(()) },
  }
}

///|
/// A chain over the supplied edges with an identity current-header restorer.
fn chain_of(
  current_version : Int,
  migrations : Array[@session_format.SessionFormatMigration],
) -> @session_format.SessionFormatChain {
  match
    @session_format.create_session_format_chain(current_version, migrations, fn(
      header,
    ) {
      Ok(header)
    }) {
    Ok(chain) => chain
    Err(error) => abort(error.message())
  }
}

///|
/// A chain-construction diagnostic, or an empty string.
fn chain_error(
  current_version : Int,
  migrations : Array[@session_format.SessionFormatMigration],
) -> String {
  match
    @session_format.create_session_format_chain(current_version, migrations, fn(
      header,
    ) {
      Ok(header)
    }) {
    Ok(_) => ""
    Err(error) => error.message()
  }
}

///|
/// A collecting output channel.
fn collector(
  events : Array[@session_format.SessionFormatEvent],
) -> @session_format.SessionFormatContext {
  { emit_event: fn(event) { events.push(event) }, }
}

///|
test "bypasses adjacent stages for current input (chain.spec.ts:80)" {
  let chain = chain_of(4, [test_migration()])
  let events : Array[@session_format.SessionFormatEvent] = []
  let header = chain_header(4)
  match chain.create_stream(header, Some(0), collector(events)) {
    Ok(stream) => {
      match stream.emit_event(chain_event()) {
        Ok(_) => ()
        Err(error) => abort(error.message())
      }
      assert_eq(stream.header(), header)
      match stream.finish() {
        Ok(cut) => assert_eq(cut, 0)
        Err(error) => abort(error.message())
      }
      assert_eq(events, [chain_event()])
    }
    Err(error) => abort(error.message())
  }
}

///|
test "composes one adjacent stage and its header conversion (chain.spec.ts:96)" {
  let chain = chain_of(4, [test_migration()])
  let events : Array[@session_format.SessionFormatEvent] = []
  match chain.create_stream(chain_header(3), Some(0), collector(events)) {
    Ok(stream) => {
      assert_eq(stream.header().version, 4)
      match stream.emit_event(chain_event()) {
        Ok(_) => ()
        Err(error) => abort(error.message())
      }
      match stream.finish() {
        Ok(cut) => assert_eq(cut, 0)
        Err(error) => abort(error.message())
      }
      assert_eq(events, [chain_event()])
    }
    Err(error) => abort(error.message())
  }
  match chain.migrate_header(chain_header(3)) {
    Ok(header) => assert_eq(header.version, 4)
    Err(error) => abort(error.message())
  }
}

///|
test "rejects invalid declarations and incomplete chain construction (chain.spec.ts:112)" {
  let base = test_migration()
  assert_true(chain_error(4, [{ ..base, name: "", }]).contains("name"))
  assert_true(chain_error(4, [{ ..base, to_version: 5, }]).contains("adjacent"))
  assert_true(
    chain_error(4, [{ ..base, from_version: 4, to_version: 5, }]).contains(
      "does not lead",
    ),
  )
  assert_true(chain_error(4, [base, base]).contains("duplicated"))
  assert_true(
    chain_error(5, [base, { ..base, from_version: 4, to_version: 5, }]).contains(
      "name",
    ),
  )
  // A lower source version has no edge: the planner refuses it as an
  // unsupported released format, not as a construction failure.
  let chain = chain_of(4, [base])
  match chain.migrate_header(chain_header(0)) {
    Ok(_) => abort("expected a missing-edge refusal")
    Err(error) => assert_true(error.message().contains("is missing"))
  }
}

///|
test "rejects newer inputs and negative versions (chain.spec.ts:180)" {
  let chain = chain_of(4, [test_migration()])
  let events : Array[@session_format.SessionFormatEvent] = []
  match chain.create_stream(chain_header(5), Some(0), collector(events)) {
    Ok(_) => abort("expected a newer-format refusal")
    Err(error) => assert_true(error.message().contains("newer"))
  }
  match chain.create_stream(chain_header(-1), Some(0), collector(events)) {
    Ok(_) => abort("expected a negative-version refusal")
    Err(error) => assert_true(error.message().contains("non-negative"))
  }
  match chain.create_stream(chain_header(3), Some(-1), collector(events)) {
    Ok(_) => abort("expected a negative-cut refusal")
    Err(error) => assert_true(error.message().contains("non-negative"))
  }
}

///|
test "classifies stage failures as unsupported and preserves explicit refusals (chain.spec.ts:192)" {
  let policy_failure = {
    ..test_migration(),
    create_stage: fn(_input) { Err(Invalid("target relationship is invalid")) },
  }
  let events : Array[@session_format.SessionFormatEvent] = []
  let failed = chain_of(4, [policy_failure])
  match failed.create_stream(chain_header(3), Some(0), collector(events)) {
    Ok(_) => abort("expected an unsupported refusal")
    Err(error) => {
      assert_true(error.message().contains("target relationship is invalid"))
      match error {
        Unsupported(_) => ()
        Invalid(_) => abort("expected Unsupported")
      }
    }
  }
  let explicit = {
    ..test_migration(),
    create_stage: fn(_input) { Err(Unsupported("explicit edge refusal")) },
  }
  match
    chain_of(4, [explicit]).create_stream(
      chain_header(3),
      Some(0),
      collector(events),
    ) {
    Ok(_) => abort("expected an explicit refusal")
    Err(error) => assert_eq(error.message(), "explicit edge refusal")
  }
  let finish_failure = {
    ..test_migration(),
    create_stage: fn(_input) {
      Ok({
        header_inherited_event_count: None,
        transform_event: fn(event, context) {
          (context.emit_event)(event)
          Ok(())
        },
        finish: fn(_context) { Err(Invalid("finish relationship is invalid")) },
      })
    },
  }
  match
    chain_of(4, [finish_failure]).create_stream(
      chain_header(3),
      Some(0),
      collector(events),
    ) {
    Ok(stream) =>
      match stream.finish() {
        Ok(_) => abort("expected a finish refusal")
        Err(error) =>
          assert_true(
            error.message().contains("finish relationship is invalid"),
          )
      }
    Err(error) => abort(error.message())
  }
  let event_failure = {
    ..test_migration(),
    create_stage: fn(_input) {
      Ok({
        header_inherited_event_count: None,
        transform_event: fn(_event, _context) {
          Err(Invalid("event relationship is invalid"))
        },
        finish: fn(_context) { Ok(0) },
      })
    },
  }
  match
    chain_of(4, [event_failure]).create_stream(
      chain_header(3),
      Some(0),
      collector(events),
    ) {
    Ok(stream) =>
      match stream.emit_event(chain_event()) {
        Ok(_) => abort("expected an event refusal")
        Err(error) =>
          assert_true(error.message().contains("event relationship is invalid"))
      }
    Err(error) => abort(error.message())
  }
}

///|
test "validates every adjacent target header and the final current header (chain.spec.ts:262)" {
  let events : Array[@session_format.SessionFormatEvent] = []
  let marker_check = {
    ..test_migration(),
    validate_target_header: fn(_header) {
      Err(Invalid("target header lacks marker"))
    },
  }
  match
    chain_of(4, [marker_check]).create_stream(
      chain_header(3),
      Some(0),
      collector(events),
    ) {
    Ok(_) => abort("expected a target-header refusal")
    Err(error) =>
      assert_true(error.message().contains("target header lacks marker"))
  }
  let patchy_header = {
    ..test_migration(),
    migrate_header: fn(_header) { Err(Invalid("historical header policy")) },
  }
  match chain_of(4, [patchy_header]).migrate_header(chain_header(3)) {
    Ok(_) => abort("expected a header-policy refusal")
    Err(error) =>
      assert_true(error.message().contains("historical header policy"))
  }
  let wrong_version = {
    ..test_migration(),
    migrate_header: fn(header) { Ok({ ..header, version: 3, }) },
  }
  match chain_of(4, [wrong_version]).migrate_header(chain_header(3)) {
    Ok(_) => abort("expected a wrong-version refusal")
    Err(error) => assert_true(error.message().contains("header returned v3"))
  }
  let bad_restore = match
    @session_format.create_session_format_chain(4, [test_migration()], fn(
      _header,
    ) {
      Ok({ ..chain_header(0), version: 0, })
    }) {
    Ok(chain) => chain
    Err(error) => abort(error.message())
  }
  match bad_restore.migrate_header(chain_header(4)) {
    Ok(_) => abort("expected a restorer-version refusal")
    Err(error) => assert_true(error.message().contains("restorer returned v0"))
  }
  let failing_restore = match
    @session_format.create_session_format_chain(4, [test_migration()], fn(
      _header,
    ) {
      Err(Invalid("current header lacks id"))
    }) {
    Ok(chain) => chain
    Err(error) => abort(error.message())
  }
  match failing_restore.migrate_header(chain_header(4)) {
    Ok(_) => abort("expected a restoration refusal")
    Err(error) =>
      assert_true(
        error.message().contains("header restoration: current header lacks id"),
      )
  }
}

///|
test "feeds later stages transformed output and checks predeclared cuts (chain.spec.ts:150)" {
  let first = test_migration()
  let second = {
    ..test_migration(),
    name: "@test/v4-to-v5",
    from_version: 4,
    to_version: 5,
    migrate_header: fn(header) { Ok({ ..header, version: 5, }) },
    create_stage: fn(input) {
      match input.source_kind {
        Transformed => Ok(identity_stage(input.source_inherited_event_count))
        Decoded => Err(Invalid("expected transformed input"))
      }
    },
  }
  let chain = chain_of(5, [first, second])
  let events : Array[@session_format.SessionFormatEvent] = []
  match chain.create_stream(chain_header(3), Some(0), collector(events)) {
    Ok(stream) => {
      assert_eq(stream.header().version, 5)
      match stream.emit_event(chain_event()) {
        Ok(_) => ()
        Err(error) => abort(error.message())
      }
      match stream.finish() {
        Ok(cut) => assert_eq(cut, 0)
        Err(error) => abort(error.message())
      }
    }
    Err(error) => abort(error.message())
  }
  let lying_stage = {
    ..test_migration(),
    create_stage: fn(input) {
      Ok({
        header_inherited_event_count: Some(2),
        transform_event: fn(event, context) {
          (context.emit_event)(event)
          Ok(())
        },
        finish: fn(_context) {
          match input.source_inherited_event_count {
            Some(cut) => Ok(cut)
            None => Ok(0)
          }
        },
      })
    },
  }
  match
    chain_of(4, [lying_stage]).create_stream(
      chain_header(3),
      Some(0),
      collector(events),
    ) {
    Ok(stream) =>
      match stream.finish() {
        Ok(_) => abort("expected a predeclared-cut refusal")
        Err(error) =>
          assert_true(
            error.message().contains("changed its predeclared inherited cut"),
          )
      }
    Err(error) => abort(error.message())
  }
  match
    chain_of(4, [lying_stage]).create_stream(
      chain_header(3),
      Some(2),
      collector(events),
    ) {
    Ok(stream) =>
      match stream.finish() {
        Ok(cut) => assert_eq(cut, 2)
        Err(error) => abort(error.message())
      }
    Err(error) => abort(error.message())
  }
}

///|
test "freezes one declared edge and emits trailing items on finish" {
  let base = test_migration()
  match @session_format.define_session_format_migration(base) {
    Ok(migration) => assert_eq(migration.name, "@test/v3-to-v4")
    Err(error) => abort(error.message())
  }
  match
    @session_format.define_session_format_migration({
      ..base,
      from_version: -1,
      to_version: 0,
    }) {
    Ok(_) => abort("expected a negative-version refusal")
    Err(error) => assert_true(error.message().contains("non-negative"))
  }
  let trailing = {
    ..test_migration(),
    create_stage: fn(_input) {
      Ok({
        header_inherited_event_count: None,
        transform_event: fn(event, context) {
          (context.emit_event)(event)
          Ok(())
        },
        finish: fn(context) {
          (context.emit_event)({
            type_: "session/end-seed",
            seq: 1,
            time: 2,
            data: Json::object({ "inherited": Json::boolean(true) }),
            ignorable: false,
            source_event_seqs: None,
            surface_op: None,
          })
          Ok(0)
        },
      })
    },
  }
  let events : Array[@session_format.SessionFormatEvent] = []
  match
    chain_of(4, [trailing]).create_stream(
      chain_header(3),
      Some(0),
      collector(events),
    ) {
    Ok(stream) => {
      match stream.finish() {
        Ok(cut) => assert_eq(cut, 0)
        Err(error) => abort(error.message())
      }
      assert_eq(events.length(), 1)
      assert_eq(events[0].type_, "session/end-seed")
    }
    Err(error) => abort(error.message())
  }
  let refusing_restore = match
    @session_format.create_session_format_chain(4, [test_migration()], fn(
      _header,
    ) {
      Err(Unsupported("current header policy"))
    }) {
    Ok(chain) => chain
    Err(error) => abort(error.message())
  }
  match refusing_restore.migrate_header(chain_header(4)) {
    Ok(_) => abort("expected a restoration refusal")
    Err(error) => assert_eq(error.message(), "current header policy")
  }
}
