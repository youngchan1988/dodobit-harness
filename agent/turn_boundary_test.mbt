// Blackbox tests for the registry-owned `turnBoundary` installation.
//
// rc.3 moves the projection definition into the agent package and has the
// registry own the registration (`a9c006f9c3`). The port keeps its constructors
// non-registering, so the host calls `install_turn_boundary` explicitly.

///|
/// One turn-boundary cell as read back through the registry, or `"absent"`
/// when the host never installed the projection.
fn boundary_turn(
  registry : @agent.AgentRegistry[TestService],
  session : @session.Session,
) -> Json? raise {
  registry.turn_boundary_of(session)
}

///|
test "installs the turnBoundary projection and reads it through the registry (projection.ts:48)" {
  let ctx : @cordis.Context[TestService] = @cordis.Context::new()
  let store = @session.SessionStore::new()
  let projections = @session_projection.SessionProjectionRegistry::new(
    ctx, store,
  )
  let registry = @agent.AgentRegistry::new(ctx)
  let session = store.create(id=@session.session_id("boundary"))
  // The host has not installed it yet: capability absence, not a failure.
  assert_eq(boundary_turn(registry, session), None)
  let _ = registry.install_turn_boundary(projections)
  let _ = session.append(@session.TurnStart({ turn: 3, }))
  let state = match boundary_turn(registry, session) {
    Some(state) => state
    None => abort("the installed registry must read the cell")
  }
  assert_eq(@agent.turn_boundary_last_turn(state), 3)
  let _ = session.append(
    @session.TurnEnd({ turn: 3, reason: @session.Completed, }),
  )
  let closed = match boundary_turn(registry, session) {
    Some(state) => state
    None => abort("the installed registry must read the cell")
  }
  // `turn/end` clears the open start and keeps the last turn.
  assert_eq(
    match closed {
      Object(fields) => fields.get("openTurnStartSeq")
      _ => None
    },
    Some(Json::null()),
  )
  assert_eq(@agent.turn_boundary_last_turn(closed), 3)
}
