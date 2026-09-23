// The loop's own lifecycle boundary: what `AgentLoop` owns and how it unwinds.
//
// Ported from deepseek-harness
// `packages/core/agent-loop/tests/scope-lifecycle.spec.ts` (1188 lines). The
// cases here are the ones whose subject is the service rather than the driver:
// scope tagging, ownership of the projection units, rollback when a lifecycle
// step is refused, and the ordering a caller observes. The cases that depend on
// real fiber-unload timing are enumerated in `loop_test.mbt`'s file header,
// which carries this stage's not-ported inventory.

///|
/// Source: `scope-lifecycle.spec.ts:236` — "tags agent.ctx with the Agent scope
/// key". TS asserts `agent.ctx[scope]` equals the scope `createScope` minted;
/// the port's `scope_of` is that same read.
test "tags agent.ctx with the Agent scope key (scope-lifecycle.spec.ts:236)" {
  let harness = loop_harness()
  let agent = loop_create(harness, "scoped", options=mock_options())
  assert_true(@scope.scope_of(agent.ctx()) is Some(_))
}

///|
/// Source: `scope-lifecycle.spec.ts:318` — "agent.ctx listeners hear only their
/// own agent (scoped dispatch end to end)". Two agents are created; a listener
/// registered on one agent's scoped context observes only that agent's turns.
test "an agent-scoped listener hears only its own agent (scope-lifecycle.spec.ts:318)" {
  let harness = loop_harness()
  let first = loop_create(harness, "listener-first", options=mock_options())
  let second = loop_create(harness, "listener-second", options=mock_options())
  let first_notes : Array[@agent.AgentNotification] = []
  let _ = harness.agents.on_notification(
    fn(_agent, notification) {
      first_notes.push(notification)
      Ok(())
    },
    first.ctx(),
  )
  harness.llm.push(text_response("one"))
  harness.llm.push(text_response("two"))
  loop_followup(harness, second, "to second")
  assert_eq(first_notes.length(), 0)
  loop_followup(harness, first, "to first")
  assert_true(first_notes.length() > 0)
}

///|
/// Source: `scope-lifecycle.spec.ts:287` — "owns the inbox projection until
/// AgentLoop unloads". The registration is an effect on the loop's own context,
/// so disposing that context removes the unit.
test "owns the inbox projection until AgentLoop unloads (scope-lifecycle.spec.ts:287)" {
  let harness = loop_harness()
  let agent = loop_create(harness, "projection-owned", options=mock_options())
  let session = agent.session()
  assert_true(
    harness.projections.state_of(session, @agent_loop.inbox_projection_key)
    is Some(_),
  )
  harness.ctx.dispose()
  assert_true(
    harness.projections.state_of(session, @agent_loop.inbox_projection_key)
    is None,
  )
}

///|
/// Source: `scope-lifecycle.spec.ts:657` — "create leaves no lifecycle state
/// when session preparation fails". A second create on an occupied id is
/// refused before any resource exists, and the live lifecycle is untouched.
test "create leaves no lifecycle state when session preparation fails (scope-lifecycle.spec.ts:657)" {
  let harness = loop_harness()
  let agent = loop_create(harness, "occupied", options=mock_options())
  let refused = match
    (try {
      let _ = loop_create(harness, "occupied", options=mock_options())
      Ok("<ok>")
    } catch {
      error => Err(@llm.error_chain(error))
    }) {
    Ok(message) => message
    Err(error) => error
  }
  assert_true(refused.contains("already exists"))
  assert_true(harness.agents.get(loop_agent_id("occupied")) is Some(_))
  assert_eq(
    harness.agents.get(loop_agent_id("occupied")).unwrap().identity(),
    agent.identity(),
  )
}

///|
/// Source: `scope-lifecycle.spec.ts:884` — "a rejecting setup publishes nothing
/// and unwinds the unpublished scope".
test "a rejecting setup publishes nothing and unwinds the unpublished scope (scope-lifecycle.spec.ts:884)" {
  let harness = loop_harness()
  let refused = match
    (try {
      let _ = harness.agents.create(@agent.CreateAgentOptions::{
        session_id: loop_agent_id("rejected-setup"),
        parent_agent: None,
        meta: None,
        inherited_event_count: None,
        seed: None,
        agent_options: Some(mock_options()),
        setup: Some(fn(_ctx, _agent) { Err("setup exploded") }),
      })
      Ok("<ok>")
    } catch {
      error => Err(@llm.error_chain(error))
    }) {
    Ok(message) => message
    Err(error) => error
  }
  assert_true(refused.contains("setup exploded"))
  assert_true(harness.agents.get(loop_agent_id("rejected-setup")) is None)
  assert_true(harness.sessions.get(loop_agent_id("rejected-setup")) is None)
}

///|
/// Source: `scope-lifecycle.spec.ts:934` — "a throwing session/created listener
/// disposes the scope (pre-nesting rollback window)". A refused creation
/// listener unwinds the entry it was announced on.
test "a refusing creation listener rolls the agent back (scope-lifecycle.spec.ts:934)" {
  let harness = loop_harness()
  let _ = harness.agents.on_serial(
    fn(_agent, event) {
      match event {
        @agent.Created(_) => Err("creation listener refused")
        @agent.TurnStopping(_, _) => Ok(())
      }
    },
    harness.ctx,
  )
  let refused = match
    (try {
      let _ = loop_create(harness, "refused-create", options=mock_options())
      Ok("<ok>")
    } catch {
      error => Err(@llm.error_chain(error))
    }) {
    Ok(message) => message
    Err(error) => error
  }
  assert_true(refused.contains("creation listener refused"))
  assert_true(harness.agents.get(loop_agent_id("refused-create")) is None)
}

///|
/// Source: `scope-lifecycle.spec.ts:690` — "AgentLoop unload is a structural
/// co-owner of every live programmatic agent". Unloading the loop's context
/// retires every agent it published.
test "an AgentLoop unload retires every live programmatic agent (scope-lifecycle.spec.ts:690)" {
  let harness = loop_harness()
  let _ = loop_create(harness, "owned-one", options=mock_options())
  let _ = loop_create(harness, "owned-two", options=mock_options())
  assert_true(harness.agents.get(loop_agent_id("owned-one")) is Some(_))
  assert_true(harness.agents.get(loop_agent_id("owned-two")) is Some(_))
  harness.ctx.dispose()
  assert_true(harness.agents.get(loop_agent_id("owned-one")) is None)
  assert_true(harness.agents.get(loop_agent_id("owned-two")) is None)
}

///|
/// Source: `scope-lifecycle.spec.ts:363` — "keeps both objects unpublished until
/// async setup completes, then announces in order". A synchronous setup runs
/// before the announcement, so what it registers is visible to the first
/// creation listener.
test "setup runs before the creation announcement (scope-lifecycle.spec.ts:363)" {
  let harness = loop_harness()
  let order : Array[String] = []
  let _ = harness.agents.on_serial(
    fn(_agent, event) {
      match event {
        @agent.Created(_) => order.push("announce")
        @agent.TurnStopping(_, _) => ()
      }
      Ok(())
    },
    harness.ctx,
  )
  let _ = harness.agents.create(@agent.CreateAgentOptions::{
    session_id: loop_agent_id("setup-first"),
    parent_agent: None,
    meta: None,
    inherited_event_count: None,
    seed: None,
    agent_options: Some(mock_options()),
    setup: Some(fn(_ctx, _agent) {
      order.push("setup")
      Ok(None)
    }),
  })
  assert_eq(order, ["setup", "announce"])
}
