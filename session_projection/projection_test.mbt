// The `session_projection` blackbox suite.
//
// Ported from deepseek-harness
// `packages/session/session-projection/tests/registry.spec.ts` (777 lines).
// Every case names the spec line it comes from; the fixtures it builds are in
// `support_test.mbt`.
//
// # Cases without a one-for-one counterpart, and why
//
// * "rejects a non-integer or negative stateVersion at register time"
//   (`registry.spec.ts:494`) ports its negative half. `state_version` is a
//   MoonBit `Int`, so the `1.5` clause has no subject and the spec's
//   `Number.isSafeInteger` guard reduces to the `>= 0` guard the port keeps.
// * "fails loud when a unit view violates its own schema"
//   (`registry.spec.ts:776`) ports the schema-violation half. The spec builds
//   that violation out of an async view (a `Promise`), which a `Json`-returning
//   view cannot produce; the port uses a view whose JSON does not match its
//   declared schema, which is the same boundary rejecting a different instance
//   of the same class of mistake.
// * The spec's `declare module` fixtures (`registry.spec.ts:24-42`) have no
//   port; `support_test.mbt` carries the four keys as four units instead.
// * `cachedSnapshot` appears in no spec case; its case is sourced to
//   `docs/subsystems/session-projection.md:256-263`, per the chain's rule that
//   a part without a spec takes its provenance from the documentation.

///|
/// The spec's `STATE_SEQUENCES` (`registry.spec.ts:122-138`): every length-four
/// state-identity sequence over at most four states.
let state_sequences : Array[Array[Int]] = [
  [0, 0, 0, 0],
  [0, 0, 0, 1],
  [0, 0, 1, 0],
  [0, 0, 1, 1],
  [0, 0, 1, 2],
  [0, 1, 0, 0],
  [0, 1, 0, 1],
  [0, 1, 0, 2],
  [0, 1, 1, 0],
  [0, 1, 1, 1],
  [0, 1, 1, 2],
  [0, 1, 2, 0],
  [0, 1, 2, 1],
  [0, 1, 2, 2],
  [0, 1, 2, 3],
]

///|
/// The spec's `identitySequences` (`registry.spec.ts:140-153`): every length-`n`
/// sequence that names a fresh identity or reuses one already named.
fn identity_sequences(length : Int) -> Array[Array[Int]] {
  let sequences : Array[Array[Int]] = []
  visit_sequences(sequences, [0], 0, length)
  sequences
}

///|
/// The recursion behind `identity_sequences`.
fn visit_sequences(
  sequences : Array[Array[Int]],
  sequence : Array[Int],
  highest : Int,
  length : Int,
) -> Unit {
  if sequence.length() == length {
    sequences.push(sequence)
    return
  }
  for value = 0; value <= highest + 1; value = value + 1 {
    let extended = sequence.copy()
    extended.push(value)
    visit_sequences(
      sequences,
      extended,
      if value > highest {
        value
      } else {
        highest
      },
      length,
    )
  }
}

///|
/// The spec's `sameIdentities` (`registry.spec.ts:155-157`).
fn same_identities(left : Array[Json], right : Array[Json]) -> Bool {
  if left.length() != right.length() {
    return false
  }
  for index = 0; index < left.length(); index = index + 1 {
    if !@session_projection.json_identity(left[index], right[index]) {
      return false
    }
  }
  true
}

///|
/// The spec's `sequenceName` (`registry.spec.ts:159-161`).
fn sequence_name(sequence : Array[Int], prefix : String) -> String {
  let parts : Array[String] = []
  for value in sequence {
    parts.push(prefix + (value + 1).to_string())
  }
  parts.join(",")
}

///|
/// The largest value in a non-empty sequence.
fn max_of(values : Array[Int]) -> Int {
  let mut highest = values[0]
  for value in values {
    if value > highest {
      highest = value
    }
  }
  highest
}

///|
/// One notification sequence rendered for a failure report.
fn render_ints(values : Array[Int]) -> String {
  let parts : Array[String] = []
  for value in values {
    parts.push(value.to_string())
  }
  "[" + parts.join(",") + "]"
}

///|
/// Whether two notification sequences differ at any position.
fn notification_mismatch(left : Array[Int], right : Array[Int]) -> Bool {
  if left.length() != right.length() {
    return true
  }
  for index = 0; index < left.length(); index = index + 1 {
    if left[index] != right[index] {
      return true
    }
  }
  false
}

///|
/// One host state, or an abort when the key is not registered.
fn state_at(
  registry : @session_projection.SessionProjectionRegistry[TestService],
  session : @session.Session,
  key : String,
) -> Json {
  match state_of(registry, session, key) {
    Some(state) => state
    None => abort("no state for key \{key}")
  }
}

///|
/// One mounted plugin fiber, or an abort.
fn expect_fiber(
  result : Result[@cordis.Fiber[TestService], @cordis.FiberError],
) -> @cordis.Fiber[TestService] {
  match result {
    Ok(fiber) => fiber
    Err(_) => abort("expected the plugin to mount")
  }
}

///|
test "supplies the exact inherited cut to live, restored, and hydrated projection initialization (registry.spec.ts:164)" {
  let (_ctx, registry, store) = mount()
  install(registry, cut_unit())
  let inherited : Array[@session.SessionEvent] = [
    turn_start_event(0, 1),
    turn_end_event(1, 1),
  ]
  let session = create_seeded_session(
    store,
    "projection-cut",
    inherited,
    inherited.length(),
    true,
  )
  assert_eq(state_of(registry, session, "test/cut"), Some(jnum(2.0)))
  let restored = restore_of(
    registry,
    checkpoint([]),
    inherited,
    0,
    inherited_event_count=inherited.length(),
  )
  assert_eq(row_at(restored.checkpoint, "test/cut").val, jnum(2.0))
  let prepared = create_prepared_session(
    "projection-cut-prepared",
    inherited,
    { ..session.header, id: sid("projection-cut-prepared"), },
    inherited.length(),
  )
  assert_eq(
    hydrate_of(registry, prepared, checkpoint([]), inherited, 0).as_of_seq,
    @session.At(seq_number(1)),
  )
  assert_eq(state_of(registry, prepared, "test/cut"), Some(jnum(2.0)))
}

///|
test "drives a registered unit over committed events and snapshots the current value (registry.spec.ts:203)" {
  let (_ctx, registry, store) = mount()
  let session = create_session(store)
  install(registry, marks_unit())
  let _ = append_mark(session, ["a"])
  let _ = append_mark(session, ["a", "b"])
  let snapshot = snapshot_of(registry, session)
  assert_eq(value_at(snapshot.values, "test/marks"), marks(["a", "b"]))
  assert_eq(snapshot.as_of_seq, cursor(session.seq().value - 1))
}

///|
test "builds the cell lazily from the full log for a unit registered after events flowed (registry.spec.ts:213)" {
  let (_ctx, registry, store) = mount()
  let session = create_session(store)
  let _ = append_mark(session, ["pre-registration"])
  install(registry, marks_unit())
  assert_eq(
    value_at(snapshot_of(registry, session).values, "test/marks"),
    marks(["pre-registration"]),
  )
  // The lazily-built cell then continues on the live drive path.
  let _ = append_mark(session, ["after"])
  assert_eq(
    value_at(snapshot_of(registry, session).values, "test/marks"),
    marks(["after"]),
  )
}

///|
test "serves init-derived state and asOfSeq -1 for an empty log (registry.spec.ts:223)" {
  let (_ctx, registry, store) = mount()
  let session = create_session(store)
  install(registry, marks_unit())
  let snapshot = snapshot_of(registry, session)
  assert_eq(snapshot.as_of_seq, @session.BeforeFirst)
  assert_eq(value_at(snapshot.values, "test/marks"), marks([]))
}

///|
test "notifies onChanged with the validated view and the causing seq, and skips same-reference applies (registry.spec.ts:231)" {
  let (_ctx, registry, store) = mount()
  let session = create_session(store)
  install(registry, marks_unit())
  let seen : Array[(String, Json, Int, String)] = []
  let _ = registry.on_changed(fn(changed, key, value, seq) {
    seen.push((key, value, seq.value, changed.id().value))
  })
  let event = append_mark(session, ["a"])
  // Non-matching event: apply returns the same reference — no notification.
  let _ = append_turn(session, 1)
  assert_eq(seen.length(), 1)
  assert_eq(
    seen[0],
    ("test/marks", marks(["a"]), event.seq.value, session.id().value),
  )
}

///|
test "does not compute a view while no change listener exists (registry.spec.ts:244)" {
  let (_ctx, registry, store) = mount()
  let session = create_session(store)
  let calls : Ref[Int] = { val: 0, }
  install(
    registry,
    stable_view_unit(fn(state) {
      calls.val = calls.val + 1
      stable_value_of(state)
    }),
  )
  let _ = append_turn(session, 1)
  let _ = append_turn(session, 2)
  assert_eq(revision_of(state_at(registry, session, "test/stable-view")), 2)
  assert_eq(calls.val, 0)
}

///|
test "publishes the first observed view and suppresses later same-reference views (registry.spec.ts:256)" {
  let (_ctx, registry, store) = mount()
  let session = create_session(store)
  let calls : Ref[Int] = { val: 0, }
  install(
    registry,
    stable_view_unit(fn(state) {
      calls.val = calls.val + 1
      stable_value_of(state)
    }),
  )
  let seen : Array[Json] = []
  let _ = registry.on_changed(fn(_changed, key, value, _seq) {
    if key == "test/stable-view" {
      seen.push(value)
    }
  })
  let _ = append_turn(session, 1)
  let _ = append_turn(session, 2)
  assert_eq(seen.length(), 1)
  assert_eq(seen[0], marks([]))
  assert_eq(calls.val, 2)
  let _ = append_mark(session, ["changed"])
  assert_eq(seen.length(), 2)
  assert_eq(seen[1], marks(["changed"]))
  assert_eq(calls.val, 3)
}

///|
test "publishes the first view after an unobserved state change (registry.spec.ts:277)" {
  let (_ctx, registry, store) = mount()
  let session = create_session(store)
  let calls : Ref[Int] = { val: 0, }
  install(
    registry,
    stable_view_unit(fn(state) {
      calls.val = calls.val + 1
      stable_value_of(state)
    }),
  )
  let first : Array[Json] = []
  let stop = registry.on_changed(fn(_changed, key, value, _seq) {
    if key == "test/stable-view" {
      first.push(value)
    }
  })
  let _ = append_turn(session, 1)
  stop()
  let _ = append_turn(session, 2)
  assert_eq(calls.val, 1)
  let resumed : Array[Json] = []
  let _ = registry.on_changed(fn(_changed, key, value, _seq) {
    if key == "test/stable-view" {
      resumed.push(value)
    }
  })
  let _ = append_turn(session, 3)
  assert_eq(first.length(), 1)
  assert_eq(first[0], marks([]))
  assert_eq(resumed.length(), 1)
  assert_eq(resumed[0], marks([]))
  assert_eq(calls.val, 2)
}

///|
test "matches every four-state identity sequence across listener gaps and raw-view identities (registry.spec.ts:302)" {
  let (_ctx, registry, store) = mount()
  let initial_state = marks(["initial"])
  let states : Ref[Array[Json]] = { val: [], }
  let views : Ref[Array[Json]] = { val: [], }
  let view_of_state : Ref[Array[Int]] = { val: [], }
  let tokens : Ref[Map[String, Int]] = { val: Map([]), }
  let computed : Ref[Array[Json]] = { val: [], }
  install(
    registry,
    @session_projection.ProjectionDefinition::new(
      "test/marks",
      marks_state_schema,
      fn(_header, _inherited) { initial_state },
      fn(state, event) {
        // The spec looks the arriving state up by event token
        // (`registry.spec.ts:314-316`); the port carries each state's index in
        // the state itself, because a MoonBit closure has no identity map to
        // key on (see the case's note below).
        let token = match mark_token(event) {
          Some(token) => token
          None => return state
        }
        let index = match tokens.val.get(token) {
          Some(index) => index
          None => return state
        }
        states.val[index]
      },
      wire=@session_projection.ProjectionWire::new(marks_schema, fn(state) {
        let index = as_int(
          field(state, "index", "a test state"),
          "a test state index",
        )
        let view = views.val[view_of_state.val[index]]
        computed.val.push(view)
        view
      }),
      state_version=1,
    ),
  )
  let mut checked = 0
  let mut report = ""
  let reported : Map[String, Bool] = Map([])
  for state_sequence in state_sequences {
    let state_count = max_of(state_sequence) + 1
    for view_sequence in identity_sequences(state_count) {
      for baseline_known in [false, true] {
        for listener_mask = 0
            listener_mask < 8
            listener_mask = listener_mask + 1 {
          let scenario = checked.to_string()
          checked = checked + 1
          let scenario_states : Array[Json] = []
          for index = 0; index < state_count; index = index + 1 {
            scenario_states.push(
              Json::object(
                Map([
                  ("marks", jstrings(["state-\{scenario}-\{index}"])),
                  ("index", jnum(index.to_double())),
                ]),
              ),
            )
          }
          let scenario_views : Array[Json] = []
          for index = 0; index < max_of(view_sequence) + 1; index = index + 1 {
            scenario_views.push(Json::object(Map([("marks", jstrings([]))])))
          }
          let scenario_tokens : Map[String, Int] = Map([])
          for index = 0; index < state_sequence.length(); index = index + 1 {
            scenario_tokens["\{scenario}:\{index}"] = state_sequence[index]
          }
          states.val = scenario_states
          views.val = scenario_views
          view_of_state.val = view_sequence
          tokens.val = scenario_tokens

          let session = create_session(store)
          let notifications : Array[Int] = []
          let stop : Ref[@cordis.Disposable?] = { val: None, }
          let set_listening = fn(listening : Bool) {
            match stop.val {
              Some(dispose) =>
                if !listening {
                  dispose()
                  stop.val = None
                }
              None =>
                if listening {
                  stop.val = Some(
                    registry.on_changed(fn(changed, key, _value, seq) {
                      if changed.id().value == session.id().value &&
                        key == "test/marks" {
                        notifications.push(seq.value)
                      }
                    }),
                  )
                }
            }
          }
          set_listening(baseline_known)
          let _ = append_mark(session, ["\{scenario}:0"])
          computed.val = []
          notifications.clear()

          let expected_views : Array[Json] = []
          let expected_notifications : Array[Int] = []
          let mut comparable : Json? = if baseline_known {
            Some(views.val[view_sequence[state_sequence[0]]])
          } else {
            None
          }
          for index = 1; index < state_sequence.length(); index = index + 1 {
            let masks : Array[Int] = [1, 2, 4]
            let listening = (listener_mask & masks[index - 1]) != 0
            set_listening(listening)
            let changed = state_sequence[index] != state_sequence[index - 1]
            if changed {
              if listening {
                let current = views.val[view_sequence[state_sequence[index]]]
                expected_views.push(current)
                let differs = match comparable {
                  None => true
                  Some(previous) =>
                    !@session_projection.json_identity(previous, current)
                }
                if differs {
                  expected_notifications.push(index)
                }
                comparable = Some(current)
              } else {
                comparable = None
              }
            }
            let _ = append_mark(session, ["\{scenario}:\{index}"])
          }
          set_listening(false)

          if !same_identities(computed.val, expected_views) ||
            notification_mismatch(notifications, expected_notifications) {
            let state_name = sequence_name(state_sequence, "v")
            if !reported.contains(state_name) {
              reported[state_name] = true
              report = report +
                "\{state_name} view=\{sequence_name(view_sequence, "r")} " +
                "baseline=\{if baseline_known { "known" } else { "unknown" }} " +
                "listeners=\{listener_mask} " +
                "expectedViews=\{expected_views.length()} actualViews=\{computed.val.length()} " +
                "expectedNotifications=\{render_ints(expected_notifications)} actualNotifications=\{render_ints(notifications)}\n"
            }
          }
          computed.val = []
        }
      }
    }
  }
  assert_eq(checked, 960)
  assert_eq(report, "")
}

///|
test "drives independently per session (cells are per-session watermarks) (registry.spec.ts:431)" {
  let (_ctx, registry, store) = mount()
  let session = create_session(store)
  let other = create_session(store)
  install(registry, marks_unit())
  let _ = append_mark(session, ["one"])
  let _ = append_mark(other, ["two"])
  assert_eq(
    value_at(snapshot_of(registry, session).values, "test/marks"),
    marks(["one"]),
  )
  assert_eq(
    value_at(snapshot_of(registry, other).values, "test/marks"),
    marks(["two"]),
  )
}

///|
test "updates host-only units without publishing them to wire listeners (registry.spec.ts:441)" {
  let (_ctx, registry, store) = mount()
  let session = create_session(store)
  install(registry, marks_unit())
  install(registry, count_unit())
  let changed : Array[String] = []
  let _ = registry.on_changed(fn(_changed, key, _value, _seq) {
    changed.push(key)
  })
  let _ = append_turn(session, 1)
  assert_eq(changed.length(), 0)
  assert_eq(state_at(registry, session, "test/count"), jnum(1.0))
  let values = snapshot_of(registry, session).values
  assert_eq(sorted_keys(values), ["test/marks"])
  assert_eq(value_at(values, "test/marks"), marks([]))
}

///|
test "shares one unit between registrants of the same key (registry.spec.ts:455)" {
  let (_ctx, registry, store) = mount()
  let session = create_session(store)
  install(registry, marks_unit())
  // One definition already serves every session (cells are keyed by session),
  // and registrants are per-session now: an agent preset mounts the same tool
  // package once per agent.
  install(registry, marks_unit())
  let _ = append_mark(session, ["kept"])
  assert_eq(
    value_at(snapshot_of(registry, session).values, "test/marks"),
    marks(["kept"]),
  )
}

///|
test "keeps the unit until the last registrant releases it (registry.spec.ts:467)" {
  let (_ctx, registry, store) = mount()
  let session = create_session(store)
  let first = register_unit(registry, marks_unit())
  let second = register_unit(registry, marks_unit())
  let _ = append_mark(session, ["kept"])
  first.dispose()
  // The regression this counts against: without last-release semantics, one
  // session ending strips the projection from every other live session,
  // because the first registrant owns the only disposer.
  assert_eq(
    value_at(snapshot_of(registry, session).values, "test/marks"),
    marks(["kept"]),
  )
  second.dispose()
  assert_eq(sorted_keys(snapshot_of(registry, session).values).length(), 0)
}

///|
test "refuses to share a key across a stateVersion change (registry.spec.ts:483)" {
  let (_ctx, registry, _store) = mount()
  install(registry, marks_unit())
  // The one incompatibility a runtime comparison can name: the versioned
  // contract says the cached state shape differs, so the two cannot share
  // cells. Everything else about a definition is functions.
  assert_eq(
    rejection(fn() raise @session_projection.ProjectionError {
      let _ = registry.register({ ..marks_unit(), state_version: 9, })
    }),
    "session projection key \"test/marks\" is already registered at stateVersion 1; refusing to share it with stateVersion 9",
  )
}

///|
test "rejects a negative stateVersion at register time (registry.spec.ts:494)" {
  let (_ctx, registry, _store) = mount()
  assert_eq(
    rejection(fn() raise @session_projection.ProjectionError {
      let _ = registry.register({ ..marks_unit(), state_version: -1, })
    }),
    "session projection \"test/marks\" stateVersion must be a non-negative integer, got -1",
  )
  // The spec's second half — a non-integer `stateVersion` (`1.5`) — has no
  // port: `state_version` is a MoonBit `Int`, so no value of the field can be
  // fractional. See this file's header.
}

///|
test "register() disposer removes the key from live faces and frees it for re-registration (registry.spec.ts:500)" {
  let (_ctx, registry, store) = mount()
  let session = create_session(store)
  let handle = register_unit(registry, marks_unit())
  let _ = append_mark(session, ["cached"])
  handle.dispose()
  assert_eq(sorted_keys(snapshot_of(registry, session).values).length(), 0)
  // The released cell stays for `checkpoint` (see the released-unit case).
  assert_eq(
    row_at(checkpoint_of(registry, session), "test/marks").val,
    marks(["cached"]),
  )
  install(registry, marks_unit())
  // Fresh registration rebuilds from the log, not from the released cell.
  assert_eq(
    value_at(snapshot_of(registry, session).values, "test/marks"),
    marks(["cached"]),
  )
}

///|
test "removes registrations and change listeners when their owning context unloads (registry.spec.ts:511)" {
  let (ctx, registry, store) = mount()
  let session = create_session(store)
  let notifications : Array[String] = []
  let plugin = @cordis.Plugin::new(
    "session-projection-contributor",
    fn(inner, _config) {
      match
        @session_projection.SessionProjectionRegistry::from_context(
          inner, unwrap_projections,
        ) {
        Some(scoped) => {
          let _ = register_unit(scoped, marks_unit())
          let _ = scoped.on_changed(fn(_changed, key, _value, _seq) {
            notifications.push(key)
          })
        }
        None => abort("the mounted plugin must resolve the registry")
      }
    },
    inject=@cordis.Inject::Names([
      @session_projection.session_projections_service,
    ]),
  )
  let fiber = expect_fiber(ctx.registry().plugin(ctx, plugin))
  let _ = append_mark(session, ["live"])
  assert_eq(notifications, ["test/marks"])
  fiber.dispose()
  let _ = append_mark(session, ["after-dispose"])
  assert_eq(notifications, ["test/marks"])
  assert_eq(sorted_keys(snapshot_of(registry, session).values).length(), 0)
}

///|
test "keeps a yielded registration live until the composite finishes using it (registry.spec.ts:528-543)" {
  let (ctx, registry, store) = mount()
  let session = create_session(store)
  let observed : Ref[Json?] = { val: None, }
  // The spec mounts a plugin whose effect yields the registration's disposer
  // and then a reader of the still-live state, and disposes the plugin fiber.
  // The port's Disposable is synchronous (`cordis/context.mbt`, `() -> Unit`),
  // so the same lifetime is proven synchronously: the composite effect runs
  // its disposers in reverse order, the reader before the registration.
  let dispose = ctx.effect(fn(scope) {
    let registration = register_unit(registry, marks_unit())
    scope.push(fn() { registration.dispose() })
    scope.push(fn() {
      observed.val = Some(state_at(registry, session, "test/marks"))
    })
  })
  let _ = append_mark(session, ["live"])
  dispose()
  assert_eq(observed.val, Some(marks(["live"])))
  assert_eq(state_of(registry, session, "test/marks"), None)
}

///|
test "snapshot serves client views and excludes host-only state (registry.spec.ts:544)" {
  let (_ctx, registry, store) = mount()
  let session = create_session(store)
  install(registry, marks_unit())
  install(registry, count_unit())
  let _ = append_mark(session, ["a", "b"])
  let values = snapshot_of(registry, session).values
  assert_eq(value_at(values, "test/marks"), marks(["a", "b"]))
  assert_false(values.contains("test/count"))
  assert_eq(state_at(registry, session, "test/count"), jnum(1.0))
  assert_false(values.contains("test/unregistered"))
}

///|
test "checkpoints every persisted unit with its stateVersion and per-cell watermark (registry.spec.ts:556)" {
  let (_ctx, registry, store) = mount()
  let session = create_session(store)
  install(registry, marks_unit())
  install(registry, { ..count_unit(), state_version: 7, })
  let event = append_mark(session, ["a"])
  let rows = checkpoint_of(registry, session)
  let marks_row = row_at(rows, "test/marks")
  assert_eq(marks_row.ver, 1)
  assert_eq(row_index(marks_row), event.seq.value)
  assert_eq(marks_row.val, marks(["a"]))
  let count_row = row_at(rows, "test/count")
  assert_eq(count_row.ver, 7)
  assert_eq(row_index(count_row), event.seq.value)
  assert_eq(count_row.val, jnum(1.0))
  // Empty log: init-derived state at watermark -1.
  let fresh = create_session(store)
  let fresh_row = row_at(checkpoint_of(registry, fresh), "test/marks")
  assert_eq(fresh_row.ver, 1)
  assert_eq(row_index(fresh_row), -1)
  assert_eq(fresh_row.val, Json::null())
}

///|
test "checkpoint states are detached clones — mutating them cannot corrupt the watermark cache (registry.spec.ts:569)" {
  let (_ctx, registry, store) = mount()
  let session = create_session(store)
  install(registry, marks_unit())
  let _ = append_mark(session, ["a"])
  let rows = checkpoint_of(registry, session)
  // Hostile (or merely careless) consumer mutates the handed-out state.
  match row_at(rows, "test/marks").val {
    Json::Object(entries) =>
      match entries.get("marks") {
        Some(Json::Array(items)) => items.push(Json::string("INJECTED"))
        _ => abort("the checkpointed state must carry a marks array")
      }
    _ => abort("the checkpointed state must be an object")
  }
  // The registry's authoritative cell is untouched: snapshot and a fresh
  // checkpoint both still serve the committed value.
  assert_eq(
    value_at(snapshot_of(registry, session).values, "test/marks"),
    marks(["a"]),
  )
  assert_eq(
    row_at(checkpoint_of(registry, session), "test/marks").val,
    marks(["a"]),
  )
}

///|
test "restoreFloor anchors one below the lowest usable watermark and at 0 for missing or mismatched rows (registry.spec.ts:582)" {
  let (_ctx, registry, _store) = mount()
  assert_true(registry.restore_floor(checkpoint([])) is None)
  install(registry, marks_unit())
  install(registry, count_unit())
  assert_eq(registry.restore_floor(checkpoint([])), Some(off(0)))
  // Lowest usable watermark is count's 5 → the anchored tail starts AT 5 (one
  // below the first needed seq 6), so the read proves seq 5 still exists.
  assert_eq(
    registry.restore_floor(
      checkpoint([
        ("test/marks", row(1, 10, marks([]))),
        ("test/count", row(1, 5, jnum(6.0))),
      ]),
    ),
    Some(off(5)),
  )
  // A version-mismatched row forces that key back to a full refold.
  assert_eq(
    registry.restore_floor(
      checkpoint([
        ("test/marks", row(2, 10, marks([]))),
        ("test/count", row(1, 5, jnum(6.0))),
      ]),
    ),
    Some(off(0)),
  )
  // A fresh (-1) row still needs the whole tail from 0.
  assert_eq(
    registry.restore_floor(
      checkpoint([
        ("test/marks", row(1, -1, Json::null())),
        ("test/count", row(1, -1, jnum(0.0))),
      ]),
    ),
    Some(off(0)),
  )
}

///|
test "restore folds the tail past each usable row and refolds from init on version mismatch (registry.spec.ts:606)" {
  let (_ctx, registry, _store) = mount()
  install(registry, marks_unit())
  install(registry, count_unit())
  let tail : Array[@session.SessionEvent] = [
    raw_event("test/mark", 3, marks(["new"])),
    turn_end_event(4, 1),
  ]
  // marks row usable (watermark 2, tail starts at 3); count row mismatched — but
  // a mismatch with baseSeq > 0 cannot silently refold: it throws for a re-read.
  assert_eq(
    rejection(fn() raise @session_projection.ProjectionError {
      let _ = registry.restore(
        checkpoint([
          ("test/marks", row(1, 2, marks(["old"]))),
          ("test/count", row(99, 2, jnum(3.0))),
        ]),
        tail,
        off(3),
        restore_header(),
        off(0),
      )
    }),
    "session projection \"test/count\" cannot restore from seq 3: its checkpoint row is missing, version-mismatched, or beyond the supplied log end; re-read from seq 0",
  )
  // The full-log re-read (baseSeq 0) refolds the mismatched key from init.
  let full : Array[@session.SessionEvent] = [
    turn_start_event(0, 1),
    raw_event("test/mark", 1, marks(["old"])),
    raw_event("test/mark", 2, marks(["old", "2"])),
    raw_event("test/mark", 3, marks(["new"])),
    turn_end_event(4, 1),
  ]
  let restored = restore_of(
    registry,
    checkpoint([
      ("test/marks", row(1, 2, marks(["old", "2"]))),
      ("test/count", row(99, 2, jnum(3.0))),
    ]),
    full,
    0,
  )
  assert_eq(restored.snapshot.as_of_seq, cursor(4))
  assert_eq(value_at(restored.snapshot.values, "test/marks"), marks(["new"]))
  assert_false(restored.snapshot.values.contains("test/count"))
  // The refreshed rows sit at the served cut, ready for a durable write-back.
  let marks_row = row_at(restored.checkpoint, "test/marks")
  assert_eq(marks_row.ver, 1)
  assert_eq(row_index(marks_row), 4)
  assert_eq(marks_row.val, marks(["new"]))
  let count_row = row_at(restored.checkpoint, "test/count")
  assert_eq(count_row.ver, 1)
  assert_eq(row_index(count_row), 4)
  assert_eq(count_row.val, jnum(5.0))
}

///|
test "restore over a suffix folds only past each row watermark and serves an exact empty-tail cut (registry.spec.ts:640)" {
  let (_ctx, registry, _store) = mount()
  install(registry, marks_unit())
  install(registry, count_unit())
  let tail : Array[@session.SessionEvent] = [
    turn_start_event(3, 2),
    turn_end_event(4, 2),
  ]
  let restored = restore_of(
    registry,
    checkpoint([
      ("test/marks", row(1, 4, marks(["done"]))),
      ("test/count", row(1, 2, jnum(3.0))),
    ]),
    tail,
    3,
  )
  assert_eq(restored.snapshot.as_of_seq, cursor(4))
  // marks already covers the tail (watermark 4): nothing re-applied.
  assert_eq(value_at(restored.snapshot.values, "test/marks"), marks(["done"]))
  // count folds exactly seqs 3 and 4 on top of its checkpoint, but remains
  // host-only.
  let count_row = row_at(restored.checkpoint, "test/count")
  assert_eq(count_row.ver, 1)
  assert_eq(row_index(count_row), 4)
  assert_eq(count_row.val, jnum(5.0))
  assert_false(restored.snapshot.values.contains("test/count"))
  // Empty tail (checkpoint is current): the cut sits at baseSeq - 1.
  let current = restore_of(
    registry,
    checkpoint([
      ("test/marks", row(1, 4, marks(["done"]))),
      ("test/count", row(1, 4, jnum(5.0))),
    ]),
    [],
    5,
  )
  assert_eq(current.snapshot.as_of_seq, cursor(4))
  assert_false(current.snapshot.values.contains("test/count"))
  assert_eq(row_at(current.checkpoint, "test/count").val, jnum(5.0))
}

///|
test "viewCheckpoint serves version-matching rows without any log and skips mismatched keys (registry.spec.ts:676)" {
  let (_ctx, registry, _store) = mount()
  install(registry, marks_unit())
  install(registry, count_unit())
  let values = view_checkpoint_of(
    registry,
    checkpoint([
      ("test/marks", row(1, 4, marks(["stored"]))),
      ("test/count", row(99, 4, jnum(5.0))),
    ]),
  )
  assert_eq(value_at(values, "test/marks"), marks(["stored"]))
  assert_false(values.contains("test/count"))
  assert_eq(
    sorted_keys(view_checkpoint_of(registry, checkpoint([]))).length(),
    0,
  )
}

///|
test "viewCheckpoint and restore exclude host-only state while retaining its checkpoint (registry.spec.ts:689)" {
  let (_ctx, registry, _store) = mount()
  install(registry, marks_unit())
  install(registry, count_unit())
  let rows = checkpoint([
    ("test/marks", row(1, 4, marks(["stored"]))),
    ("test/count", row(1, 4, jnum(5.0))),
  ])
  let values = view_checkpoint_of(registry, rows)
  assert_eq(sorted_keys(values), ["test/marks"])
  assert_eq(value_at(values, "test/marks"), marks(["stored"]))
  let restored = restore_of(registry, rows, [], 5)
  assert_eq(sorted_keys(restored.snapshot.values), ["test/marks"])
  assert_eq(row_at(restored.checkpoint, "test/count").val, jnum(5.0))
}

///|
test "rejects version-matching rows whose state no longer matches the registered schema (registry.spec.ts:714)" {
  let (_ctx, registry, _store) = mount()
  install(registry, marks_unit())
  let drifted = checkpoint([
    (
      "test/marks",
      row(1, 2, Json::object(Map([("marks", Json::string("not-an-array"))]))),
    ),
  ])
  assert_eq(sorted_keys(view_checkpoint_of(registry, drifted)).length(), 0)
  assert_eq(
    rejection(fn() raise @session_projection.ProjectionError {
      let _ = registry.restore(drifted, [], off(3), restore_header(), off(0))
    }),
    "session projection \"test/marks\" state rejected: marks must be an array",
  )
}

///|
test "restore rejects a row claiming events past the supplied log end (shrunk log ⇒ re-read) (registry.spec.ts:731)" {
  let (_ctx, registry, _store) = mount()
  install(registry, count_unit())
  let rows = checkpoint([("test/count", row(1, 9, jnum(10.0)))])
  // The anchored floor sits ON the watermark, so the tail read must return at
  // least seq 9 from an intact log…
  assert_eq(registry.restore_floor(rows), Some(off(9)))
  // …an intact log serves the anchor event and the checkpoint stands as-is.
  let anchored = restore_of(registry, rows, [turn_end_event(9, 2)], 9)
  assert_eq(sorted_keys(anchored.snapshot.values).length(), 0)
  assert_eq(row_at(anchored.checkpoint, "test/count").val, jnum(10.0))
  // …while a log crash-repaired down to fewer events returns an empty tail: the
  // row overreaches the proven end and a tail read cannot fix this key.
  assert_eq(
    rejection(fn() raise @session_projection.ProjectionError {
      let _ = registry.restore(rows, [], off(9), restore_header(), off(0))
    }),
    "session projection \"test/count\" cannot restore from seq 9: its checkpoint row is missing, version-mismatched, or beyond the supplied log end; re-read from seq 0",
  )
  // The full re-read discards the overreaching row and refolds from init.
  let events : Array[@session.SessionEvent] = [
    turn_start_event(0, 1),
    turn_end_event(1, 1),
  ]
  let restored = restore_of(registry, rows, events, 0)
  assert_eq(restored.snapshot.as_of_seq, cursor(1))
  assert_eq(sorted_keys(restored.snapshot.values).length(), 0)
  assert_eq(row_at(restored.checkpoint, "test/count").val, jnum(2.0))
}

///|
test "fails loud when a unit view violates its own schema (registry.spec.ts:776)" {
  let (_ctx, registry, store) = mount()
  let session = create_session(store)
  install(
    registry,
    @session_projection.ProjectionDefinition::new(
      "test/marks",
      marks_state_schema,
      fn(_header, _inherited) { Json::null() },
      fn(state, _event) { state },
      wire=@session_projection.ProjectionWire::new(marks_schema, fn(_state) {
        // A payload the declared wire shape does not admit: the boundary parse
        // rejects it before it leaves.
        Json::string("not-an-object")
      }),
      state_version=1,
    ),
  )
  assert_eq(
    rejection(fn() raise @session_projection.ProjectionError {
      let _ = registry.snapshot(session)
    }),
    "session projection \"test/marks\" view rejected: must be an object",
  )
}

///|
test "cachedSnapshot reads only materialized cells and omits the keys it cannot serve (docs/subsystems/session-projection.md:256)" {
  let (_ctx, registry, store) = mount()
  let session = create_session(store)
  install(registry, marks_unit())
  install(registry, count_unit())
  // The unit was registered after the session existed, so no cell is
  // materialized yet: the read is a hint and serves nothing.
  assert_true(cached_snapshot_of(registry, session) is None)
  let _ = append_mark(session, ["a"])
  let cached = match cached_snapshot_of(registry, session) {
    Some(cached) => cached
    None => abort("the drive must have materialized the cell")
  }
  assert_eq(cached.as_of_seq, cursor(0))
  assert_eq(value_at(cached.values, "test/marks"), marks(["a"]))
  // The host-only key is driven but never viewed.
  assert_false(cached.values.contains("test/count"))
  assert_eq(state_at(registry, session, "test/count"), jnum(1.0))
  // A selection that matches no client-visible key serves no cut at all.
  assert_true(
    cached_snapshot_keys_of(registry, session, ["test/absent"]) is None,
  )
  // A cut is only as new as its oldest cached cell: a unit materialized on the
  // live drive and a unit installed by a cold read agree at the earlier
  // watermark, and the served values come from both.
  let older = create_session(store)
  let _ = append_mark(older, ["a"])
  let _ = append_mark(older, ["b"])
  install(registry, stable_view_unit(fn(state) { stable_value_of(state) }))
  let _ = hydrate_of(
    registry,
    older,
    checkpoint([]),
    [raw_event("test/mark", 0, marks(["a"]))],
    0,
  )
  let mixed = match cached_snapshot_of(registry, older) {
    Some(mixed) => mixed
    None => abort("both cached cells must serve a cut")
  }
  assert_eq(mixed.as_of_seq, cursor(0))
  assert_eq(value_at(mixed.values, "test/marks"), marks(["b"]))
  assert_eq(value_at(mixed.values, "test/stable-view"), marks(["a"]))
}

///|
test "snapshot and viewCheckpoint serve only the selected client-visible keys (docs/subsystems/session-projection.md:253)" {
  let (_ctx, registry, store) = mount()
  let session = create_session(store)
  install(registry, marks_unit())
  install(registry, count_unit())
  let _ = append_mark(session, ["a"])
  // A selection naming the client-visible key serves it and nothing else…
  let selected = snapshot_keys_of(registry, session, ["test/marks"])
  assert_eq(sorted_keys(selected.values), ["test/marks"])
  // …a selection naming a host-only key serves no value, while state
  // materialization remains complete and unaffected by the selection…
  let host_only = snapshot_keys_of(registry, session, ["test/count"])
  assert_eq(sorted_keys(host_only.values).length(), 0)
  assert_eq(state_at(registry, session, "test/count"), jnum(1.0))
  // An unregistered key reads as absence rather than as an error.
  assert_true(state_of(registry, session, "test/absent") is None)
  // …and the zero-I/O rung filters the same way.
  let rows = checkpoint([
    ("test/marks", row(1, 0, marks(["stored"]))),
    ("test/count", row(1, 0, jnum(1.0))),
  ])
  assert_eq(
    sorted_keys(view_checkpoint_keys_of(registry, rows, ["test/count"])).length(),
    0,
  )
  assert_eq(
    sorted_keys(view_checkpoint_keys_of(registry, rows, ["test/marks"])),
    ["test/marks"],
  )
}

///|
test "from_context resolves the mounted registry and declines an absent or foreign service (docs/subsystems/session-projection.md:205)" {
  // Nothing is mounted: the read is absence, not an error.
  let bare : @cordis.Context[TestService] = @cordis.Context::new()
  assert_true(
    @session_projection.SessionProjectionRegistry::from_context(
      bare, unwrap_projections,
    )
    is None,
  )
  // Another service answering to the registry's name resolves to nothing, so a
  // host that mounts the wrong plugin is declined rather than misread.
  let foreign : @cordis.Context[TestService] = @cordis.Context::new()
  let _ = expect_registered(
    foreign.provide(
      @session_projection.session_projections_service,
      Sessions(@session.SessionStore::new()),
    ),
  )
  assert_true(
    @session_projection.SessionProjectionRegistry::from_context(
      foreign, unwrap_projections,
    )
    is None,
  )
  // The name really does resolve to that other service — the reader declined a
  // value it cannot use, not a missing one.
  match foreign.get(@session_projection.session_projections_service) {
    Some(Sessions(store)) => assert_eq(store.message_projections().length(), 0)
    _ => abort("the foreign service must be readable under that name")
  }
  // The mounted registry resolves, and the handle it hands back drives the
  // same registrations the provider holds.
  let (ctx, registry, store) = mount()
  let resolved = match
    @session_projection.SessionProjectionRegistry::from_context(
      ctx, unwrap_projections,
    ) {
    Some(resolved) => resolved
    None => abort("the mounted registry must resolve")
  }
  install(resolved, marks_unit())
  let session = create_session(store)
  let _ = append_mark(session, ["a"])
  assert_eq(
    value_at(snapshot_of(registry, session).values, "test/marks"),
    marks(["a"]),
  )
}

///|
test "onChanged delivers to every live listener and a disposer removes exactly its own (docs/subsystems/session-projection.md:227)" {
  let (_ctx, registry, store) = mount()
  let session = create_session(store)
  install(registry, marks_unit())
  let first : Array[String] = []
  let second : Array[String] = []
  let stop_first = registry.on_changed(fn(_changed, _key, _value, _seq) {
    first.push("first")
  })
  let _ = registry.on_changed(fn(_changed, _key, _value, _seq) {
    second.push("second")
  })
  let _ = append_mark(session, ["a"])
  assert_eq(first.length(), 1)
  assert_eq(second.length(), 1)
  stop_first()
  let _ = append_mark(session, ["b"])
  assert_eq(first.length(), 1)
  assert_eq(second.length(), 2)
}

///|
test "a unit view that violates its own schema fails the drive, which the store contains and reports (docs/subsystems/session-projection.md:102)" {
  let (_ctx, registry, store) = mount()
  let warnings : Array[String] = []
  store.set_warning_sink(fn(message) { warnings.push(message) })
  let session = create_session(store)
  install(
    registry,
    @session_projection.ProjectionDefinition::new(
      "test/marks",
      marks_state_schema,
      fn(_header, _inherited) { Json::null() },
      fn(state, event) {
        match event.data {
          @session.Extension(name, payload) =>
            if name == "test/mark" {
              payload
            } else {
              state
            }
          _ => state
        }
      },
      wire=@session_projection.ProjectionWire::new(marks_schema, fn(_state) {
        Json::string("not-an-object")
      }),
      state_version=1,
    ),
  )
  let _ = registry.on_changed(fn(_changed, _key, _value, _seq) { () })
  let _ = append_mark(session, ["a"])
  // The state advanced — the failure is in the publication, not in the fold —
  // and the append still succeeded because the store contains what a listener
  // raises.
  assert_eq(state_at(registry, session, "test/marks"), marks(["a"]))
  assert_eq(warnings.length(), 1)
  assert_true(warnings[0].contains("session/event listener threw"))
  assert_true(warnings[0].contains("view rejected"))
}

///|
test "hydrate reuses a cut it already installed and never moves a cell backwards (docs/subsystems/session-projection.md:259)" {
  let (_ctx, registry, _store) = mount()
  install(registry, marks_unit())
  install(registry, count_unit())
  let inherited : Array[@session.SessionEvent] = [
    turn_start_event(0, 1),
    turn_end_event(1, 1),
  ]
  // A prepared session over a fork-inherited prefix carries `is_seeded`, which
  // is what pairs the non-zero inherited count with the seed.
  let prepared = create_prepared_session(
    "hydrate-reuse",
    inherited,
    { ..restore_header(), id: sid("hydrate-reuse"), is_seeded: true, },
    inherited.length(),
  )
  let first = hydrate_of(registry, prepared, checkpoint([]), inherited, 0)
  assert_eq(first.as_of_seq, cursor(1))
  assert_eq(value_at(first.values, "test/marks"), marks([]))
  // Every cell already sits at the cut, so the second call reuses them.
  let second = hydrate_of(registry, prepared, checkpoint([]), inherited, 0)
  assert_eq(second.as_of_seq, cursor(1))
  assert_eq(value_at(second.values, "test/marks"), marks([]))
  // A shorter cut restores at its own end but cannot pull an already-newer
  // cell back down to it.
  let shorter = hydrate_of(
    registry,
    prepared,
    checkpoint([]),
    [inherited[0]],
    0,
  )
  assert_eq(shorter.as_of_seq, cursor(0))
  // An empty tail hydrates at the cursor one below its base.
  let empty = hydrate_of(registry, prepared, checkpoint([]), [], 2)
  assert_eq(empty.as_of_seq, cursor(1))
  assert_eq(sorted_keys(empty.values), ["test/marks"])
  // A live read then materializes what the cold read left alone, advancing the
  // cells to the session's own end and leaving the host-only key out.
  assert_eq(state_at(registry, prepared, "test/marks"), Json::null())
  // count folded the two inherited events and then the constructor-owned
  // marker at seq 2, which is the "advance the suffix exactly once" half.
  assert_eq(state_at(registry, prepared, "test/count"), jnum(3.0))
}

///|
test "restore rejects a suffix that does not continue at its baseSeq (docs/subsystems/session-projection.md:312)" {
  let (_ctx, registry, _store) = mount()
  install(registry, count_unit())
  let rows = checkpoint([("test/count", row(1, 2, jnum(3.0)))])
  // The supplied events must start at the floor they were read from: a hole
  // there would fold a log the caller never read.
  assert_eq(
    rejection(fn() raise @session_projection.ProjectionError {
      let _ = registry.restore(
        rows,
        [turn_end_event(5, 1)],
        off(3),
        restore_header(),
        off(0),
      )
    }),
    "session projection \"test/count\" cannot restore across missing seq 3",
  )
}

// ---------------------------------------------------------------------------
// rc.3 retained readers (`registration-reader.spec.ts`).
//
// The port has no Promise and no asynchronous activation window, so the
// spec's await-before-publish / unload-before-handoff cases have no
// counterpart (see `projection.mbt`'s header); the synchronous kernel — the
// reader a released registration retains, the original-unit rule, and single
// reference release — is what the cases below pin.

///|
test "retained reader folds new events after release without rejoining snapshots or notifications (registration-reader.spec.ts:35)" {
  let (_ctx, registry, store) = mount()
  let session = create_session(store)
  let handle = register_unit(registry, counter_unit("test/reader", 1, 1))
  let changed : Array[String] = []
  let _ = registry.on_changed(fn(_changed, key, _value, _seq) {
    changed.push(key)
  })
  assert_eq(handle.state_of(session), jnum(0.0))
  let _ = append_turn_start(session, 1)
  assert_eq(handle.state_of(session), jnum(1.0))
  assert_eq(changed.length(), 1)
  handle.dispose()
  let _ = append_turn_start(session, 2)
  // The drive no longer reaches the released unit, but the reader does.
  assert_eq(handle.state_of(session), jnum(2.0))
  assert_eq(changed.length(), 1)
  assert_eq(snapshot_of(registry, session).values.length(), 0)
  // The checkpoint keeps the released cell exactly as the retained read
  // advanced it: the reader folded turn 2 (seq 1) into `2`.
  let released_row = row_at(checkpoint_of(registry, session), "test/reader")
  assert_eq(released_row.seq, cursor(1))
  assert_eq(released_row.val, jnum(2.0))
  // A Session the released unit never saw folds from the full log on demand.
  let later = create_session(store)
  let _ = append_turn_start(later, 1)
  assert_eq(handle.state_of(later), jnum(1.0))
}

///|
test "keeps the original unit when the same key is registered with a new stateVersion (registration-reader.spec.ts:66)" {
  let (_ctx, registry, store) = mount()
  let session = create_session(store)
  let original = register_unit(registry, counter_unit("test/reader", 1, 1))
  assert_eq(original.state_of(session), jnum(0.0))
  original.dispose()
  let replacement = register_unit(registry, counter_unit("test/reader", 2, 10))
  let _ = append_turn_start(session, 1)
  // The old handle still reads through its own unit and its own cell; the new
  // registration starts its cell from `init` over the full log.
  assert_eq(original.state_of(session), jnum(1.0))
  assert_eq(replacement.state_of(session), jnum(10.0))
  assert_eq(
    value_at(snapshot_of(registry, session).values, "test/reader"),
    jnum(10.0),
  )
}

///|
test "reads only the selected unit without materializing unrelated registrations (registration-reader.spec.ts:84)" {
  let (_ctx, registry, store) = mount()
  let session = create_session(store)
  let unrelated_inits : Ref[Int] = { val: 0, }
  let _ = register_unit(
    registry,
    @session_projection.ProjectionDefinition::new(
      "test/unrelated-reader",
      nonnegative_int_schema,
      fn(_header, _inherited) {
        unrelated_inits.val = unrelated_inits.val + 1
        jnum(0.0)
      },
      fn(state, _event) { state },
      state_version=1,
    ),
  )
  let handle = register_unit(registry, counter_unit("test/reader", 1, 1))
  assert_eq(handle.state_of(session), jnum(0.0))
  assert_eq(unrelated_inits.val, 0)
}

///|
test "releases one reference once under double disposal and owner unload (registration-reader.spec.ts:88)" {
  let (ctx, registry, store) = mount()
  let session = create_session(store)
  let retained = register_unit(registry, counter_unit("test/reader", 1, 1))
  // The second registration rides a plugin fiber, the spec's `owner`.
  let owner_handle : Ref[@session_projection.ProjectionHandle?] = { val: None, }
  let plugin = @cordis.Plugin::new(
    "retained-reader-owner",
    fn(inner, _config) {
      match
        @session_projection.SessionProjectionRegistry::from_context(
          inner, unwrap_projections,
        ) {
        Some(scoped) =>
          owner_handle.val = Some(
            register_unit(scoped, counter_unit("test/reader", 1, 1)),
          )
        None => abort("the mounted plugin must resolve the registry")
      }
    },
    inject=@cordis.Inject::Names([
      @session_projection.session_projections_service,
    ]),
  )
  let fiber = expect_fiber(ctx.registry().plugin(ctx, plugin))
  let handle = match owner_handle.val {
    Some(handle) => handle
    None => abort("the owner must retain its handle")
  }
  let _ = append_turn_start(session, 1)
  fiber.dispose()
  handle.dispose()
  handle.dispose()
  // One of the two references is still held by `retained`.
  assert_eq(
    value_at(snapshot_of(registry, session).values, "test/reader"),
    jnum(1.0),
  )
  assert_eq(handle.state_of(session), jnum(1.0))
  retained.dispose()
  assert_eq(snapshot_of(registry, session).values.length(), 0)
}

///|
test "freezes a released unit: checkpoints keep its last cell while every live face skips it (registry.spec.ts:589)" {
  let (_ctx, registry, store) = mount()
  let session = create_session(store)
  let marks_handle = register_unit(registry, marks_unit())
  install(registry, count_unit())
  let released = append_mark(session, ["released"])
  assert_true(registry.summary_keys().contains("test/marks"))
  marks_handle.dispose()

  let after = append_mark(session, ["after"])
  let fresh = create_session(store)
  assert_false(registry.summary_keys().contains("test/marks"))
  assert_eq(snapshot_of(registry, session).values.length(), 0)
  assert_true(cached_snapshot_of(registry, session) is None)
  // The deprecated key read reports a released key as absent, and its
  // materializing pass advances only live units.
  assert_eq(state_of(registry, session, "test/marks"), None)
  assert_eq(state_of(registry, session, "test/count"), Some(jnum(2.0)))

  // No drive, snapshot, or materializing read advanced the released cell.
  let rows = checkpoint_of(registry, session)
  assert_eq(sorted_row_keys(rows), ["test/count", "test/marks"])
  assert_eq(row_at(rows, "test/marks").val, marks(["released"]))
  assert_eq(row_at(rows, "test/marks").seq, cursor(released.seq.value))
  assert_eq(row_at(rows, "test/count").val, jnum(2.0))
  assert_eq(row_at(rows, "test/count").seq, cursor(after.seq.value))
  // A Session created after the release never gets a cell for the unit.
  let fresh_rows = checkpoint_of(registry, fresh)
  assert_eq(sorted_row_keys(fresh_rows), ["test/count"])
  assert_eq(row_index(row_at(fresh_rows, "test/count")), -1)

  // Restore paths consult only live units, so the frozen row neither lowers
  // the floor, gets viewed, nor comes back through a cold read.
  assert_eq(registry.restore_floor(rows), Some(off(after.seq.value)))
  assert_eq(view_checkpoint_of(registry, rows).length(), 0)
  let events = [released, after]
  let restored = restore_of(registry, rows, events, 0)
  assert_eq(restored.snapshot.values.length(), 0)
  assert_eq(sorted_row_keys(restored.checkpoint), ["test/count"])
  let prepared = create_prepared_session(
    "projection-hydrate-released",
    events,
    { ..restore_header(), id: sid("projection-hydrate-released"), },
    0,
  )
  let hydrated = hydrate_of(registry, prepared, rows, events, 0)
  assert_eq(hydrated.values.length(), 0)
  assert_true(!checkpoint_of(registry, prepared).contains("test/marks"))
}

///|
test "re-registering a released key refolds the Session instead of continuing the frozen cell (registry.spec.ts:634)" {
  let (_ctx, registry, store) = mount()
  let session = create_session(store)
  let handle = register_unit(registry, marks_unit())
  let _ = append_mark(session, ["released"])
  handle.dispose()
  let _ = append_mark(session, ["after"])
  assert_eq(
    row_at(checkpoint_of(registry, session), "test/marks").val,
    marks(["released"]),
  )
  let replacement = register_unit(registry, marks_unit())
  assert_eq(replacement.state_of(session), marks(["after"]))
  assert_eq(
    row_at(checkpoint_of(registry, session), "test/marks").val,
    marks(["after"]),
  )
  assert_eq(
    value_at(snapshot_of(registry, session).values, "test/marks"),
    marks(["after"]),
  )
}

///|
test "binds a reader to one Session without reading state, and keeps it after release (registration-reader.spec.ts:44)" {
  let (_ctx, registry, store) = mount()
  let session = create_session(store)
  let handle = register_unit(registry, counter_unit("test/reader", 1, 1))
  let read = handle.reader_for(session)
  // Binding reads nothing; the first call folds the log as it is at that time.
  let _ = append_turn_start(session, 1)
  assert_eq(read(), jnum(1.0))
  handle.dispose()
  let _ = append_turn_start(session, 2)
  assert_eq(read(), jnum(2.0))
  assert_eq(snapshot_of(registry, session).values.length(), 0)
  // The checkpoint carries the released unit's cell as the retained reader
  // last advanced it.
  let row = row_at(checkpoint_of(registry, session), "test/reader")
  assert_eq(row.seq, cursor(1))
  assert_eq(row.val, jnum(2.0))
}

///|
test "keeps the bound unit through owner release and version replacement (registration-reader.spec.ts:84)" {
  let (_ctx, registry, store) = mount()
  let session = create_session(store)
  let handle = register_unit(registry, counter_unit("test/reader", 1, 1))
  let read = handle.reader_for(session)
  handle.dispose()
  // The released entry has no cell yet, so the checkpoint is empty.
  assert_eq(checkpoint_of(registry, session).length(), 0)
  let replacement = register_unit(registry, counter_unit("test/reader", 2, 10))
  let changed : Array[String] = []
  let _ = registry.on_changed(fn(_changed, key, _value, _seq) {
    changed.push(key)
  })
  let _ = append_turn_start(session, 1)
  // The retained reader keeps folding its ORIGINAL unit; the replacement folds
  // its own `init` over the full log.
  assert_eq(read(), jnum(1.0))
  assert_eq(handle.state_of(session), jnum(1.0))
  assert_eq(replacement.state_of(session), jnum(10.0))
  assert_eq(
    value_at(snapshot_of(registry, session).values, "test/reader"),
    jnum(10.0),
  )
  assert_eq(changed.length(), 1)
  assert_eq(row_at(checkpoint_of(registry, session), "test/reader").ver, 2)
}

// ---------------------------------------------------------------------------
// rc.3 Session-summary key set (`summary.spec.ts`).

///|
test "derives the summary set from the registered units and their marks (summary.spec.ts:80)" {
  let (_ctx, registry, _store) = mount()
  let _ = register_unit(registry, counter_unit("test/reader", 1, 1))
  let _ = register_unit(registry, summary_excluded_unit())
  let keys = registry.summary_keys()
  assert_eq(sorted_strings(keys), ["test/reader"])
  assert_false(keys.contains("test/summary-excluded"))
  // The set is stable while the key table is unchanged.
  assert_true(physical_equal(registry.summary_keys(), keys))
}

///|
test "refuses a second registration of one key with a different summary membership (summary.spec.ts:97)" {
  let (_ctx, registry, _store) = mount()
  let _ = register_unit(registry, counter_unit("test/reader", 1, 1))
  assert_eq(
    rejection(fn() raise @session_projection.ProjectionError {
      let _ = registry.register({
        ..counter_unit("test/reader", 1, 1),
        wire: Some(
          @session_projection.ProjectionWire::new(
            nonnegative_int_schema,
            fn(state) { state },
            summary=false,
          ),
        ),
      })
    }),
    "session projection key \"test/reader\" is already registered with summary=true; refusing to share it with summary=false",
  )
}

///|
test "rebuilds the summary set only when a registration or its disposal changes the key table (summary.spec.ts:110)" {
  let (_ctx, registry, _store) = mount()
  let empty = registry.summary_keys()
  assert_eq(empty.length(), 0)
  let handle = register_unit(registry, counter_unit("test/reader", 1, 1))
  let registered = registry.summary_keys()
  assert_false(physical_equal(registered, empty))
  assert_eq(sorted_strings(registered), ["test/reader"])
  assert_true(physical_equal(registry.summary_keys(), registered))
  handle.dispose()
  let disposed = registry.summary_keys()
  assert_false(physical_equal(disposed, registered))
  assert_eq(disposed.length(), 0)
}

///|
test "serves a summary-shaped block through the key-taking checkpoint face (summary.spec.ts:131)" {
  let (_ctx, registry, _store) = mount()
  let _ = register_unit(registry, marks_unit())
  let _ = register_unit(registry, summary_excluded_unit())
  let rows = checkpoint([
    ("test/marks", row(1, 3, marks(["kept"]))),
    ("test/summary-excluded", row(1, 4, jnum(7.0))),
  ])
  let summary = view_checkpoint_keys_of(registry, rows, registry.summary_keys())
  assert_eq(sorted_keys(summary), ["test/marks"])
  assert_eq(value_at(summary, "test/marks"), marks(["kept"]))
  // Without the key subset the complete face still serves the marked key.
  let complete = view_checkpoint_of(registry, rows)
  assert_eq(sorted_keys(complete), ["test/marks", "test/summary-excluded"])
  assert_eq(value_at(complete, "test/summary-excluded"), jnum(7.0))
}

///|
test "serves cached summary cells through the key-taking cached face (summary.spec.ts:149)" {
  let (_ctx, registry, store) = mount()
  let _ = register_unit(registry, marks_unit())
  let _ = register_unit(registry, summary_excluded_unit())
  let session = create_session(store)
  let _ = append_turn_start(session, 1)
  let summary = cached_snapshot_keys_of(
    registry,
    session,
    registry.summary_keys(),
  )
  assert_eq(
    value_at(
      match summary {
        Some(snapshot) => snapshot.values
        None => abort("the kept cell is materialized, so the cut exists")
      },
      "test/marks",
    ),
    marks([]),
  )
  let complete = match cached_snapshot_of(registry, session) {
    Some(snapshot) => snapshot.values
    None => abort("both cells are materialized")
  }
  assert_eq(sorted_keys(complete), ["test/marks", "test/summary-excluded"])
  assert_eq(value_at(complete, "test/summary-excluded"), jnum(1.0))
}

///|
test "reports an empty summary set while the complete face still serves the marked units (summary.spec.ts:165)" {
  let (_ctx, registry, store) = mount()
  let _ = register_unit(registry, summary_excluded_unit())
  let session = create_session(store)
  let _ = append_turn_start(session, 1)
  assert_eq(registry.summary_keys().length(), 0)
  // A key selection that matches nothing yields no cut, while the complete
  // face still serves the excluded unit.
  assert_true(
    cached_snapshot_keys_of(registry, session, registry.summary_keys()) is None,
  )
  let complete = match cached_snapshot_of(registry, session) {
    Some(snapshot) => snapshot.values
    None => abort("the excluded cell is materialized")
  }
  assert_eq(sorted_keys(complete), ["test/summary-excluded"])
  assert_eq(value_at(complete, "test/summary-excluded"), jnum(1.0))
}

///|
test "the deprecated keyed read still materializes every unit (compatibility.spec.ts:129)" {
  let (_ctx, registry, store) = mount()
  let session = create_session(store)
  let _ = register_unit(registry, marks_unit())
  let _ = register_unit(registry, count_unit())
  let _ = append_turn_start(session, 1)
  // The registry-level read folds the selected key and every other unit, and
  // produces no wire view for the host-only one.
  assert_eq(state_at(registry, session, "test/marks"), Json::null())
  assert_eq(state_at(registry, session, "test/count"), jnum(1.0))
}
