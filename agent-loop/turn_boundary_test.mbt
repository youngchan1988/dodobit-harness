// The `turnBoundary` projection unit the loop registers.
//
// Ported from deepseek-harness `packages/core/agent-loop/src/index.ts:45-94`
// (`turnBoundaryProjectionDefinition`). The definition has no spec of its own —
// it is the resume anchor `agent.ts:108` reads and the loop's own host cell —
// so this suite cites the source it ports, per the chain's rule for a part
// without a spec.

///|
/// Fold one session's log through the turn-boundary unit.
fn fold_turn_boundary(session : @session.Session) -> Json {
  let mut state = @agent_loop.turn_boundary_initial_state()
  for event in session.snapshot_events() {
    state = @agent_loop.apply_turn_boundary(state, event)
  }
  state
}

///|
/// One field of a folded cell.
fn boundary_field(state : Json, name : String) -> Json {
  match state {
    Object(fields) =>
      match fields.get(name) {
        Some(value) => value
        None => Json::null()
      }
    _ => Json::null()
  }
}

///|
/// Source: `index.ts:60-65` — the initial cell has no open turn, no step
/// boundary, and turn `0`.
test "the initial turn-boundary cell is empty (index.ts:60)" {
  let state = @agent_loop.turn_boundary_initial_state()
  assert_eq(boundary_field(state, "openTurnStartSeq"), Json::null())
  assert_eq(boundary_field(state, "lastStepStartSeq"), Json::null())
  assert_eq(boundary_field(state, "lastStepBoundary"), Json::null())
  assert_eq(boundary_field(state, "lastTurn"), Json::number(0.0))
}

///|
/// Source: `index.ts:66-93` — `turn/start` opens the turn and records its
/// number, `step/start`/`step/end` move the last boundary, `turn/end` closes
/// the turn and leaves the step coordinates alone.
test "folds turn and step boundaries in log order (index.ts:66)" {
  let store = @session.SessionStore::new()
  let session = store.create(id=@session.session_id("boundary"))
  let _ = session.append(@session.TurnStart({ turn: 1, }))
  let opened = fold_turn_boundary(session)
  assert_eq(boundary_field(opened, "openTurnStartSeq"), Json::number(0.0))
  assert_eq(boundary_field(opened, "lastTurn"), Json::number(1.0))
  let _ = session.append(@session.StepStart({ turn: 1, step: 1, }))
  let stepped = fold_turn_boundary(session)
  assert_eq(boundary_field(stepped, "lastStepStartSeq"), Json::number(1.0))
  assert_eq(
    boundary_field(stepped, "lastStepBoundary"),
    Json::object({ "kind": Json::string("start"), "seq": Json::number(1.0) }),
  )
  let _ = session.append(@session.StepEnd({ turn: 1, step: 1, }))
  let ended_step = fold_turn_boundary(session)
  assert_eq(
    boundary_field(ended_step, "lastStepBoundary"),
    Json::object({ "kind": Json::string("end"), "seq": Json::number(2.0) }),
  )
  // `step/end` is not a step start, so the start coordinate is unchanged.
  assert_eq(boundary_field(ended_step, "lastStepStartSeq"), Json::number(1.0))
  let _ = session.append(
    @session.TurnEnd({ turn: 1, reason: @session.Completed, }),
  )
  let closed = fold_turn_boundary(session)
  assert_eq(boundary_field(closed, "openTurnStartSeq"), Json::null())
  assert_eq(boundary_field(closed, "lastTurn"), Json::number(1.0))
  assert_eq(boundary_field(closed, "lastStepStartSeq"), Json::number(1.0))
}

///|
/// Source: `index.ts:90-92` — every other event type returns the state
/// unchanged.
test "leaves the cell untouched for unrelated events (index.ts:90)" {
  let store = @session.SessionStore::new()
  let session = store.create(id=@session.session_id("boundary-quiet"))
  let _ = session.append(@session.TurnStart({ turn: 4, }))
  let before = fold_turn_boundary(session)
  let _ = session.append(
    @session.UserMessage(
      @llm.create_user_message(
        id=@llm.message_id("one"),
        content=[@llm.Text({ text: "hi", })],
        source=@llm.User,
      ),
    ),
    surface_op=@session.Append,
  )
  assert_eq(fold_turn_boundary(session), before)
}

///|
/// Source: `index.ts:45-53` — the persisted cell's shape is validated, so a
/// corrupt one is refused rather than folded.
test "rejects a malformed persisted cell (index.ts:45)" {
  assert_eq(
    @agent_loop.validate_turn_boundary_state(Json::string("nope")),
    Err("turnBoundary state must be an object"),
  )
  assert_eq(
    @agent_loop.validate_turn_boundary_state(
      Json::object({
        "openTurnStartSeq": Json::null(),
        "lastStepStartSeq": Json::null(),
        "lastStepBoundary": Json::null(),
        "lastTurn": Json::number(-1.0),
      }),
    ),
    Err("turnBoundary.lastTurn must be a non-negative integer"),
  )
  assert_eq(
    @agent_loop.validate_turn_boundary_state(
      Json::object({
        "openTurnStartSeq": Json::number(1.5),
        "lastStepStartSeq": Json::null(),
        "lastStepBoundary": Json::null(),
        "lastTurn": Json::number(0.0),
      }),
    ),
    Err("turnBoundary.openTurnStartSeq must be a non-negative integer or null"),
  )
  assert_eq(
    @agent_loop.validate_turn_boundary_state(
      Json::object({
        "openTurnStartSeq": Json::null(),
        "lastStepStartSeq": Json::null(),
        "lastStepBoundary": Json::object({
          "kind": Json::string("middle"),
          "seq": Json::number(0.0),
        }),
        "lastTurn": Json::number(0.0),
      }),
    ),
    Err("turnBoundary.lastStepBoundary.kind must be \"start\" or \"end\""),
  )
  assert_eq(
    @agent_loop.validate_turn_boundary_state(
      @agent_loop.turn_boundary_initial_state(),
    ),
    Ok(()),
  )
}

///|
/// Source: `index.ts:56-94` — the registered unit carries the TS key and
/// stateVersion.
test "registers under the TS key and stateVersion (index.ts:56)" {
  let definition = @agent_loop.turn_boundary_projection_definition()
  assert_eq(definition.key, "turnBoundary")
  assert_eq(definition.state_version, 2)
}

///|
/// Source: `index.ts:45-53` — the accepting arms, so the validator's refusals
/// above are balanced by the shapes it admits.
test "accepts a fully populated persisted cell (index.ts:45)" {
  assert_eq(
    @agent_loop.validate_turn_boundary_state(
      Json::object({
        "openTurnStartSeq": Json::number(3.0),
        "lastStepStartSeq": Json::number(5.0),
        "lastStepBoundary": Json::object({
          "kind": Json::string("end"),
          "seq": Json::number(6.0),
        }),
        "lastTurn": Json::number(2.0),
      }),
    ),
    Ok(()),
  )
  // An absent optional coordinate is the `null` arm, and a present integer is
  // the other one.
  assert_eq(
    @agent_loop.validate_turn_boundary_state(
      Json::object({
        "openTurnStartSeq": Json::number(0.0),
        "lastStepStartSeq": Json::null(),
        "lastStepBoundary": Json::null(),
        "lastTurn": Json::number(0.0),
      }),
    ),
    Ok(()),
  )
}

///|
/// Source: `index.ts:45-53` — the remaining refusal arms.
test "rejects every malformed coordinate (index.ts:45)" {
  assert_eq(
    @agent_loop.validate_turn_boundary_state(
      Json::object({
        "openTurnStartSeq": Json::null(),
        "lastStepStartSeq": Json::string("five"),
        "lastStepBoundary": Json::null(),
        "lastTurn": Json::number(0.0),
      }),
    ),
    Err("turnBoundary.lastStepStartSeq must be a non-negative integer or null"),
  )
  assert_eq(
    @agent_loop.validate_turn_boundary_state(
      Json::object({
        "openTurnStartSeq": Json::null(),
        "lastStepStartSeq": Json::null(),
        "lastStepBoundary": Json::null(),
      }),
    ),
    Err("turnBoundary.lastTurn must be a non-negative integer"),
  )
  assert_eq(
    @agent_loop.validate_turn_boundary_state(
      Json::object({
        "openTurnStartSeq": Json::null(),
        "lastStepStartSeq": Json::null(),
        "lastStepBoundary": Json::string("start"),
        "lastTurn": Json::number(0.0),
      }),
    ),
    Err("turnBoundary.lastStepBoundary must be an object or null"),
  )
  assert_eq(
    @agent_loop.validate_turn_boundary_state(
      Json::object({
        "openTurnStartSeq": Json::null(),
        "lastStepStartSeq": Json::null(),
        "lastStepBoundary": Json::object({ "seq": Json::number(1.0) }),
        "lastTurn": Json::number(0.0),
      }),
    ),
    Err("turnBoundary.lastStepBoundary.kind must be \"start\" or \"end\""),
  )
}

///|
/// Source: `index.ts:66-93` — a boundary the fold cannot read is dropped rather
/// than half-adopted: the next `step/start` writes a fresh, complete one.
test "drops an unreadable boundary rather than half-adopting it (index.ts:66)" {
  let store = @session.SessionStore::new()
  let session = store.create(id=@session.session_id("boundary-repair"))
  let _ = session.append(@session.TurnStart({ turn: 1, }))
  let _ = session.append(@session.StepStart({ turn: 1, step: 1, }))
  // A persisted cell whose boundary coordinates are unreadable.
  let corrupt = Json::object({
    "openTurnStartSeq": Json::number(-1.0),
    "lastStepStartSeq": Json::number(-1.0),
    "lastStepBoundary": Json::object({ "kind": Json::string("sideways") }),
    "lastTurn": Json::number(0.0),
  })
  let events = session.snapshot_events()
  let next = @agent_loop.apply_turn_boundary(
    corrupt,
    events[events.length() - 1],
  )
  assert_eq(
    boundary_field(next, "lastStepBoundary"),
    Json::object({ "kind": Json::string("start"), "seq": Json::number(1.0) }),
  )
  assert_eq(boundary_field(next, "openTurnStartSeq"), Json::null())
  assert_eq(boundary_field(next, "lastStepStartSeq"), Json::number(1.0))
}
