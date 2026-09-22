// Blackbox tests for the live handle's value surface: its accessors, the two
// capability records a host composes it from, the handle's disposer, and the
// prompt-assembly context builder.
//
// These have no single spec case behind them — they pin the shape the two
// spec-derived suites leave implicit, so a change to any of them is visible.

///|
test "a composed agent reports its identity, options, session, inbox, and status (runtime-types.ts:163)" {
  let ctx : @cordis.Context[TestService] = @cordis.Context::new()
  let session_id = @session.session_id("composed")
  let session = stub_session("composed")
  let options : @agent.AgentOptions = {
    ..@agent.AgentOptions::none(),
    provider: Some("alpha"),
    model: Some("a1"),
  }
  let agent = @agent.Agent::new(
    id=session_id,
    session~,
    ctx~,
    options~,
    inbox=@agent.Inbox::empty(),
  )
  assert_eq(agent.id(), session_id)
  assert_eq(agent.options().provider, Some("alpha"))
  assert_eq(agent.session().id().value, "composed")
  assert_true(agent.ctx().same_scope(ctx, @agent.agent_service))
  assert_eq(agent.status(), @agent.Idle)
  assert_eq(@agent.Idle.label(), "idle")
  assert_eq(@agent.Running.label(), "running")
  // The status cell is shared: a write is what every holder observes.
  agent.set_status(@agent.Running)
  assert_eq(agent.status(), @agent.Running)
  assert_eq(agent.inbox().next_turn().length(), 0)
  assert_eq(agent.inbox().next_step().length(), 0)
}

///|
test "the unattached driver degrades exactly as documented (runtime-types.ts:183)" {
  let driver = @agent.AgentDriver::unattached()
  // Quiescence already holds, so waiting is the identity.
  (driver.when_idle)()
  // Maintenance runs to completion synchronously.
  let ran : Ref[Bool] = { val: false, }
  (driver.run_maintenance)(fn() { ran.val = true })
  assert_true(ran.val)
  // The five loop-owned actions are inert rather than throwing.
  (driver.cancel)(
    @session.AgentCancelCause::User,
    @agent.CancelOptions::discard_inbox(),
  )
  (driver.send)(user_message("x"), @session.NextTurn, true)
  (driver.followup)(user_message("x"))
  (driver.steer)(user_message("x"))
  (driver.inject)(user_message("x"))
  assert_false(@agent.CancelOptions::discard_inbox().keep_inbox)
}

///|
test "the empty inbox owns nothing and refuses every mutation (runtime-types.ts:48)" {
  let inbox = @agent.Inbox::empty()
  assert_eq(inbox.next_turn().length(), 0)
  assert_eq(inbox.next_step().length(), 0)
  inbox.append(@session.NextTurn, user_message("x"))
  inbox.prepend(@session.NextStep, user_message("x"))
  assert_false(inbox.replace(@llm.message_id("x"), user_message("y")))
  assert_false(inbox.remove(@llm.message_id("x")))
  inbox.clear()
  assert_eq(inbox.splice(@session.NextTurn, 0, 1, []).length(), 0)
  assert_eq(@session.NextTurn.label(), "next-turn")
  assert_eq(@agent.inbox_target_label(@session.NextStep), "next-step")
}

///|
test "a composed inbox delegates every operation to its driver (runtime-types.ts:48)" {
  let appended : Ref[Array[String]] = { val: [], }
  let inbox = @agent.Inbox::new(
    next_turn=fn() { [user_message("pending")] },
    next_step=fn() { [] },
    clear=fn() { appended.val.push("clear") },
    append=fn(_target, message) {
      appended.val.push("append:" + message.id.value)
    },
    prepend=fn(_target, message) {
      appended.val.push("prepend:" + message.id.value)
    },
    replace=fn(_id, _message) { true },
    remove=fn(_id) { true },
    splice=fn(_target, _start, _delete_count, inserted) { inserted },
  )
  assert_eq(inbox.next_turn().length(), 1)
  let message = user_message("x")
  inbox.append(@session.NextTurn, message)
  inbox.prepend(@session.NextStep, message)
  assert_true(inbox.replace(message.id, message))
  assert_true(inbox.remove(message.id))
  assert_eq(inbox.splice(@session.NextTurn, 0, 0, [message]).length(), 1)
  inbox.clear()
  assert_eq(appended.val, ["append:msg-x", "prepend:msg-x", "clear"])
}

///|
test "a handle tears down exactly the agent it owns (index.ts:160)" {
  let ctx : @cordis.Context[TestService] = @cordis.Context::new()
  let agent = stub_agent(ctx, "owned")
  let disposed : Ref[Array[String]] = { val: [], }
  let handle = @agent.AgentHandle::new(agent~, dispose=fn() {
    disposed.val.push(agent.id().value)
  })
  assert_eq(handle.agent().id(), agent.id())
  handle.dispose()
  assert_eq(disposed.val, ["owned"])
}

///|
test "a retained dispatcher reuses its carrier and can be asked for it (dispatch.ts:107)" {
  let (ctx, registry) = mount()
  let agent = stub_agent(ctx, "carried")
  let carrier = @agent.agent_carrier(agent)
  let events = @agent.agent_events(registry, agent, carrier~)
  assert_eq(events.carrier().key(), carrier.key())
  let heard : Array[String] = []
  let _ = registry.on_notification(
    fn(_agent, notification) {
      match notification {
        @agent.Status(status) => heard.push(status.label())
        _ => ()
      }
      Ok(())
    },
    ctx,
  )
  events.emit(@agent.Status(@agent.Running))
  assert_eq(heard, ["running"])
  // The one-shot helpers build the same dispatcher without retaining it.
  @agent.emit_agent_event(registry, agent, @agent.Status(@agent.Idle))
  assert_eq(heard, ["running", "idle"])
  assert_eq(
    @agent.emit_serial_agent_event(registry, agent, @agent.TurnStopping(2)),
    Ok(()),
  )
}

///|
test "the assembly context names the agent and its scope together (dispatch.ts:174)" {
  let ctx : @cordis.Context[TestService] = @cordis.Context::new()
  let agent = stub_agent(ctx, "assembled")
  let context = @agent.assemble_context_for(agent)
  assert_eq(context.scope, @scope.scope_of(agent.ctx()))
  assert_eq(context.string_field(@agent.agent_id_field), Some("assembled"))
  assert_true(context.field(@agent.agent_identity_field) is Some(_))
}

///|
test "the request-error waterfall composes a recovery action (runtime-types.ts:353)" {
  let (ctx, registry) = mount()
  let agent = stub_agent(ctx, "recovering")
  let seen : Ref[Array[String]] = { val: [], }
  let _ = registry.on_request_error(
    fn(_agent, payload, _next) {
      seen.val.push(payload.provider)
      Some(@agent.Retry)
    },
    ctx,
  )
  let decision = @agent.agent_events(registry, agent).waterfall_request_error(
    @agent.RequestErrorPayload::{
      turn: 1,
      step: 1,
      provider: "alpha",
      failure: llm_failure("boom", "UNKNOWN"),
      retry_policy: None,
      signal: @agent.CancelSignal::new(),
    },
    fn() { None },
  )
  assert_eq(decision, Ok(Some(@agent.Retry)))
  assert_eq(seen.val, ["alpha"])
}
