// The `turnBoundary` projection unit, owned by the agent service.
//
// Moved from `agent-loop/loop.mbt` where 0.2.1-rc.2 declared it. rc.3's
// `a9c006f9c3` moves the definition into `@deepseek-ai/dsh-agent`
// (`packages/core/agent/src/projection.ts`) so the registry can own the
// registration and expose `turnBoundaryOf(session)`; `stateVersion 2` and the
// fold are unchanged.
//
// # Deviations from the TS source, all deliberate
//
// **The projection is `Json`, as every projection in this port is.** The TS
// `stateSchema` is zod; the port's `ProjectionDefinition` carries `Json` state
// with an explicit validator (`session_projection/types.mbt`), so the schema's
// job is done by `validate_turn_boundary_state` and the field names are the TS
// wire names verbatim.

///|
/// One optional sequence coordinate as JSON `null` or a non-negative integer.
/// Source: `projection.ts:9` — `zod.number().int().nonnegative().nullable()`.
fn turn_boundary_seq_json(seq : @session.SessionSeq?) -> Json {
  match seq {
    Some(value) => Json::number(value.value.to_double())
    None => Json::null()
  }
}

///|
/// One optional step boundary as JSON `null` or `{ kind, seq }`.
/// Source: `projection.ts:11-14`.
fn turn_boundary_boundary_json(boundary : StepBoundary?) -> Json {
  match boundary {
    Some(boundary) =>
      Json::object({
        "kind": Json::string(
          match boundary.kind {
            BoundaryStart => "start"
            BoundaryEnd => "end"
          },
        ),
        "seq": Json::number(boundary.seq.value.to_double()),
      })
    None => Json::null()
  }
}

///|
/// Admit one persisted non-negative integer as a sequence coordinate.
fn turn_boundary_seq_of(value : Int) -> @session.SessionSeq? {
  match @session.session_seq(value) {
    Ok(seq) => Some(seq)
    Err(_) => None
  }
}

///|
/// Read one optional sequence coordinate back out of a cell.
fn turn_boundary_read_seq(
  fields : Map[String, Json],
  name : String,
) -> @session.SessionSeq? {
  match fields.get(name) {
    Some(Number(value, ..)) => turn_boundary_seq_of(value.to_int())
    _ => None
  }
}

///|
/// Read one optional step boundary back out of a cell.
fn turn_boundary_read_boundary(
  fields : Map[String, Json],
  name : String,
) -> StepBoundary? {
  match fields.get(name) {
    Some(Object(inner)) => {
      let kind = match inner.get("kind") {
        Some(String(kind)) => kind
        _ => return None
      }
      let seq = match inner.get("seq") {
        Some(Number(value, ..)) => value.to_int()
        _ => return None
      }
      let kind = match kind {
        "start" => BoundaryStart
        "end" => BoundaryEnd
        _ => return None
      }
      match turn_boundary_seq_of(seq) {
        Some(seq) => Some({ kind, seq, })
        None => None
      }
    }
    _ => None
  }
}

///|
/// Serialize one turn-boundary cell.
/// Source: `projection.ts:16-23` `init`.
fn turn_boundary_state(
  open_turn_start_seq : @session.SessionSeq?,
  last_step_start_seq : @session.SessionSeq?,
  last_step_boundary : StepBoundary?,
  last_turn : Int,
) -> Json {
  Json::object({
    "openTurnStartSeq": turn_boundary_seq_json(open_turn_start_seq),
    "lastStepStartSeq": turn_boundary_seq_json(last_step_start_seq),
    "lastStepBoundary": turn_boundary_boundary_json(last_step_boundary),
    "lastTurn": Json::number(last_turn.to_double()),
  })
}

///|
/// Whether one JSON value is a non-negative integer.
fn turn_boundary_is_count(value : Json) -> Bool {
  match value {
    Number(raw, ..) => raw >= 0.0 && raw.to_int().to_double() == raw
    _ => false
  }
}

///|
/// Accept one persisted turn-boundary cell.
/// Source: `projection.ts:8-23` — the `stateSchema` of the definition.
pub fn validate_turn_boundary_state(value : Json) -> Result[Unit, String] {
  let fields = match value {
    Object(fields) => fields
    _ => return Err("turnBoundary state must be an object")
  }
  let nullable_seq = fn(name : String) -> Result[Unit, String] {
    match fields.get(name) {
      None | Some(Null) => Ok(())
      Some(found) =>
        if turn_boundary_is_count(found) {
          Ok(())
        } else {
          Err(
            "turnBoundary." + name + " must be a non-negative integer or null",
          )
        }
    }
  }
  match nullable_seq("openTurnStartSeq") {
    Err(message) => return Err(message)
    Ok(_) => ()
  }
  match nullable_seq("lastStepStartSeq") {
    Err(message) => return Err(message)
    Ok(_) => ()
  }
  match fields.get("lastTurn") {
    Some(found) =>
      if turn_boundary_is_count(found) {
        ()
      } else {
        return Err("turnBoundary.lastTurn must be a non-negative integer")
      }
    None => return Err("turnBoundary.lastTurn must be a non-negative integer")
  }
  match fields.get("lastStepBoundary") {
    None | Some(Null) => Ok(())
    Some(Object(inner)) =>
      match inner.get("kind") {
        Some(String(kind)) =>
          if kind == "start" || kind == "end" {
            Ok(())
          } else {
            Err(
              "turnBoundary.lastStepBoundary.kind must be \"start\" or \"end\"",
            )
          }
        _ =>
          Err("turnBoundary.lastStepBoundary.kind must be \"start\" or \"end\"")
      }
    Some(_) => Err("turnBoundary.lastStepBoundary must be an object or null")
  }
}

///|
/// The `lastTurn` field of one serialized turn-boundary cell.
/// Source: the `TurnBoundaryProjection.lastTurn` the loop reads
/// (`agent-loop/src/agent.ts:108`).
pub fn turn_boundary_last_turn(state : Json) -> Int {
  match state {
    Object(fields) => {
      let raw = match fields.get("last_turn") {
        Some(value) => value
        None =>
          match fields.get("lastTurn") {
            Some(value) => value
            None => return 0
          }
      }
      match raw {
        Number(last, ..) => last.to_int()
        _ => 0
      }
    }
    _ => 0
  }
}

///|
/// Fold one session event into a turn-boundary cell.
/// Source: `projection.ts:24-46` — the `apply` switch, arm for arm. The default
/// arm returns the state unchanged, which is why every unmatched event type is
/// a no-op.
pub fn apply_turn_boundary(state : Json, event : @session.SessionEvent) -> Json {
  let fields = match state {
    Object(fields) => fields
    _ => return state
  }
  let open_turn_start_seq = turn_boundary_read_seq(fields, "openTurnStartSeq")
  let last_step_start_seq = turn_boundary_read_seq(fields, "lastStepStartSeq")
  let last_step_boundary = turn_boundary_read_boundary(
    fields, "lastStepBoundary",
  )
  let last_turn = turn_boundary_last_turn(state)
  match event.data {
    @session.TurnStart(data) =>
      turn_boundary_state(
        Some(event.seq),
        last_step_start_seq,
        last_step_boundary,
        data.turn,
      )
    @session.TurnEnd(_) =>
      turn_boundary_state(
        None,
        last_step_start_seq,
        last_step_boundary,
        last_turn,
      )
    @session.StepStart(_) =>
      turn_boundary_state(
        open_turn_start_seq,
        Some(event.seq),
        Some({ kind: BoundaryStart, seq: event.seq, }),
        last_turn,
      )
    @session.StepEnd(_) =>
      turn_boundary_state(
        open_turn_start_seq,
        last_step_start_seq,
        Some({ kind: BoundaryEnd, seq: event.seq, }),
        last_turn,
      )
    _ => state
  }
}

///|
/// The turn-boundary cell's initial value.
/// Source: `projection.ts:17-22` — the definition's `init`.
pub fn turn_boundary_initial_state() -> Json {
  turn_boundary_state(None, None, None, 0)
}

///|
/// Host projection of agent turn and step boundaries.
/// Source: `projection.ts:48-68` `turnBoundaryProjectionDefinition`
/// (stateVersion 2, unchanged from agent-loop's prior owner).
pub fn turn_boundary_projection_definition() -> @session_projection.ProjectionDefinition {
  @session_projection.ProjectionDefinition::new(
    "turnBoundary",
    validate_turn_boundary_state,
    fn(_header, _inherited) { turn_boundary_initial_state() },
    fn(state, event) { apply_turn_boundary(state, event) },
    wire=@session_projection.ProjectionWire::new(validate_turn_boundary_state, fn(
      value,
    ) {
      value
    }),
    state_version=2,
  )
}
