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
  let carries_inbox = fn() {
    let snapshot = harness.projections.snapshot(session) catch {
      @session_projection.Rejected(message) =>
        abort("snapshot rejected: " + message)
    }
    snapshot.values.get(@agent_loop.inbox_projection_key) is Some(_)
  }
  assert_true(carries_inbox())
  harness.ctx.dispose()
  assert_false(carries_inbox())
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
        parent_source: None,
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
/// Source: `resume.spec.ts:656` — "resume announces the Session before setup
/// and the composed Agent afterward" (`bf4ab8be26`). Setup therefore runs with
/// the store-owned write gate open, while the Agent is still unpublished.
test "announces the Session before setup and the agent after (resume.spec.ts:656)" {
  let harness = loop_harness()
  let order : Array[String] = []
  let session_id = loop_agent_id("setup-order")
  let session_live : Ref[Bool] = { val: false, }
  let agent_published : Ref[Bool] = { val: false, }
  let append_refusal : Ref[String?] = { val: None, }
  let _ = harness.sessions.on_created(fn(session) {
    if session.id() == session_id {
      order.push("session/created")
    }
  })
  let _ = harness.agents.on_serial(
    fn(_agent, event) {
      match event {
        @agent.Created(_) => order.push("agent/created")
        @agent.TurnStopping(_, _) => ()
      }
      Ok(())
    },
    harness.ctx,
  )
  let _ = harness.agents.create(@agent.CreateAgentOptions::{
    session_id,
    parent_source: None,
    meta: None,
    inherited_event_count: None,
    seed: None,
    agent_options: Some(mock_options()),
    setup: Some(fn(_ctx, agent) {
      order.push("setup")
      // The Session is announced and writable; the Agent is not published.
      session_live.val = harness.sessions.get(session_id) is Some(_)
      agent_published.val = harness.agents.get(session_id) is Some(_)
      append_refusal.val = try {
        agent.inbox().append(@session.NextStep, user_message("setup context"))
        None
      } catch {
        error => Some(@llm.error_chain(error))
      }
      Ok(
        Some(
          @agent.AgentSetupCommit::new(commit=fn() {
            order.push("commit")
            Ok(())
          }),
        ),
      )
    }),
  })
  assert_eq(order, ["session/created", "setup", "commit", "agent/created"])
  assert_true(session_live.val)
  assert_false(agent_published.val)
  assert_eq(append_refusal.val, None)
}

///|
/// The creation options one disposal case uses.
fn disposal_options(id : String) -> @agent.CreateAgentOptions[AgentLoopHost] {
  {
    ..@agent.CreateAgentOptions::of(loop_agent_id(id)),
    agent_options: Some(mock_options()),
  }
}

///|
/// Source: `input-lifecycle.spec.ts:44` — "waits for admitted maintenance after
/// a queue-clear failure before releasing its Session". The synchronous port has
/// no in-flight maintenance to drain, so the same contract is that a refused
/// clear is collected while the scope still unwinds and both registries still
/// drop the Agent and Session; the failure reaches the warning sink.
test "releases the Agent and Session after a refused queue clear (input-lifecycle.spec.ts:44)" {
  let warnings : Array[String] = []
  let harness = loop_harness(warnings~)
  let handle = harness.agents.create(disposal_options("clear-failure"))
  let agent = handle.agent()
  let scope_disposed : Ref[Bool] = { val: false, }
  let _ = agent
    .ctx()
    .effect(fn(agent_scope) {
      agent_scope.push(fn() { scope_disposed.val = true })
    })
  // An out-of-range persisted splice latches the inbox fold, so the disposal's
  // discard-and-clear refuses at `current()`.
  let _ = agent
    .session()
    .append(
      @session.AgentInboxSpliced({
        target: @session.NextTurn,
        start: 0,
        removed_count: Some(1),
        inserted: [],
        canceled: false,
      }),
    ) catch {
      _ => abort("the corrupting splice must be accepted")
    }
  handle.dispose()
  assert_true(scope_disposed.val)
  assert_true(harness.agents.get(agent.id()) is None)
  assert_true(harness.sessions.get(agent.id()) is None)
  // The refusal is collected and reported at the disposal boundary; the
  // suberror renders by name (the inbox fold rejection).
  assert_true(
    warnings.any(fn(message) {
      message.contains("disposal failed") && message.contains("ProjectionError")
    }),
  )
}

///|
/// Source: `cancel.spec.ts:335` — "does not start an idle Agent after disposal
/// begins". A wake raised from a scope teardown listener is ignored: the
/// lifetime ends before the cancel, so no turn opens over the session being
/// released.
test "ignores a wake raised during disposal (cancel.spec.ts:335)" {
  let harness = loop_harness()
  let handle = harness.agents.create(disposal_options("late-wake"))
  let agent = handle.agent()
  let _ = agent
    .ctx()
    .effect(fn(agent_scope) {
      agent_scope.push(fn() {
        (agent.driver().followup)(user_message("late wake")) catch {
          _ => ()
        }
      })
    })
  handle.dispose()
  let types = agent
    .session()
    .snapshot_events()
    .map(fn(event) { event.event_type() })
  assert_false(types.contains("turn/start"))
  assert_false(types.contains("request/header"))
  assert_eq(roles(agent.session().derive_messages()), [])
}
