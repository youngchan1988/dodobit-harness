// Blackbox tests for the registration mechanics shared by the two event
// containers and for a scoped agent's routing.
//
// Source: `events.ts:288-302` `on` — registration order is delivery order, a
// prepended listener claims the nearest position, a `global` listener bypasses
// the scope filter, and a disposer names exactly its own registration.

///|
test "registration order is delivery order, and prepend claims the nearest position (events.ts:288)" {
  let (ctx, registry) = mount()
  let order : Array[String] = []
  let record = fn(label : String) {
    fn(_agent, notification) {
      match notification {
        @agent.Status(_) => order.push(label)
        _ => ()
      }
      Ok(())
    }
  }
  let dispose_first = registry.on_notification(record("first"), ctx)
  let _ = registry.on_notification(record("second"), ctx)
  let _ = registry.on_notification(record("prepended"), ctx, prepend=true)
  let agent = stub_agent(ctx, "ordered")
  @agent.agent_events(registry, agent).emit(@agent.Status(@agent.Running))
  assert_eq(order, ["prepended", "first", "second"])
  // The returned capability removes exactly its own registration, once.
  assert_true(dispose_first())
  assert_false(dispose_first())
  order.clear()
  @agent.agent_events(registry, agent).emit(@agent.Status(@agent.Running))
  assert_eq(order, ["prepended", "second"])
}

///|
test "a global listener bypasses the scope filter; a scoped one does not (events.ts:165)" {
  let (ctx, registry) = mount()
  let key = @scope.ScopeKey::new()
  let scope = match @scope.create_scope(ctx, key) {
    Ok(scope) => scope
    Err(_) => abort("could not mint a scope")
  }
  // A live agent in that scope: its carrier routes to the scope key.
  let agent = @agent.Agent::new(
    id=@session.session_id("scoped"),
    session=stub_session("scoped"),
    ctx=scope.ctx(),
  )
  assert_eq(@agent.agent_carrier(agent).key(), Some(key))
  let heard : Array[String] = []
  let _ = registry.on_notification(
    fn(_agent, _notification) {
      heard.push("scoped-owner")
      Ok(())
    },
    scope.ctx(),
  )
  let _ = registry.on_notification(
    fn(_agent, _notification) {
      heard.push("global")
      Ok(())
    },
    scope.ctx(),
    global=true,
  )
  // A listener owned by an unrelated SCOPE is excluded: the carrier admits a
  // tagged listener only for the dispatch key or one of its ancestors, and
  // events flow up that chain, never down or sideways.
  let stranger_key = @scope.ScopeKey::new()
  let stranger = match @scope.create_scope(ctx, stranger_key) {
    Ok(scope) => scope
    Err(_) => abort("could not mint a second scope")
  }
  let _ = registry.on_notification(
    fn(_agent, _notification) {
      heard.push("stranger")
      Ok(())
    },
    stranger.ctx(),
  )
  // An untagged listener, by contrast, is admitted for any dispatch key.
  let untagged : @cordis.Context[TestService] = @cordis.Context::new()
  let _ = registry.on_notification(
    fn(_agent, _notification) {
      heard.push("untagged")
      Ok(())
    },
    untagged,
  )
  @agent.agent_events(registry, agent).emit(@agent.Status(@agent.Running))
  assert_eq(heard, ["scoped-owner", "global", "untagged"])
  stranger.dispose()
  scope.dispose()
}

///|
test "a scoped agent's assembly context names that scope (dispatch.ts:174)" {
  let (ctx, _registry) = mount()
  let key = @scope.ScopeKey::new()
  let scope = match @scope.create_scope(ctx, key) {
    Ok(scope) => scope
    Err(_) => abort("could not mint a scope")
  }
  let agent = @agent.Agent::new(
    id=@session.session_id("scoped-assembly"),
    session=stub_session("scoped-assembly"),
    ctx=scope.ctx(),
  )
  let context = @agent.assemble_context_for(agent)
  assert_eq(context.scope, Some(key))
  assert_eq(
    context.string_field(@agent.agent_id_field),
    Some("scoped-assembly"),
  )
  scope.dispose()
}

///|
test "the pre-step waterfall composes prepend, short-circuit, and disposal (events.ts:288)" {
  let (ctx, registry) = mount()
  let order : Array[String] = []
  let _ = registry.on_pre_step(
    fn(_agent, _payload, next) {
      order.push("outer")
      next()
    },
    ctx,
  )
  let dispose_inner = registry.on_pre_step(
    fn(_agent, _payload, _next) {
      order.push("inner")
      @agent.Reject
    },
    ctx,
    prepend=true,
  )
  let agent = stub_agent(ctx, "composed")
  let decision = @agent.agent_events(registry, agent).waterfall_pre_step(
    @agent.PreStepPayload::{
      turn: 1,
      step: 1,
      messages: [],
      signal: @agent.CancelSignal::new(),
      model_selection: test_model_selection(),
    },
    fn() {
      order.push("default")
      @agent.Enter(@agent.EnterStep::{
        messages: [],
        starts_request_series: false,
      })
    },
  )
  // The prepended listener ran first and returned without delegating, so the
  // outer listener and the default continuation never ran.
  assert_eq(order, ["inner"])
  assert_eq(decision, Ok(@agent.Reject))
  assert_true(dispose_inner())
  order.clear()
  let _ = @agent.agent_events(registry, agent).waterfall_pre_step(
    @agent.PreStepPayload::{
      turn: 1,
      step: 1,
      messages: [],
      signal: @agent.CancelSignal::new(),
      model_selection: test_model_selection(),
    },
    fn() {
      order.push("default")
      @agent.Enter(@agent.EnterStep::{
        messages: [],
        starts_request_series: false,
      })
    },
  )
  assert_eq(order, ["outer", "default"])
}

///|
test "the driver record of a composed agent is the one it was built with (runtime-types.ts:183)" {
  let ctx : @cordis.Context[TestService] = @cordis.Context::new()
  let calls : Ref[Array[String]] = { val: [], }
  let driver : @agent.AgentDriver = {
    ..@agent.AgentDriver::unattached(),
    cancel: fn(_cause, _options) { calls.val.push("cancel") },
  }
  let agent = @agent.Agent::new(
    id=@session.session_id("driven"),
    session=stub_session("driven"),
    ctx~,
    driver~,
  )
  (agent.driver().cancel)(
    @session.AgentCancelCause::User,
    @agent.CancelOptions::discard_inbox(),
  )
  assert_eq(calls.val, ["cancel"])
}
