// Blackbox tests for the fused agent dispatcher and the twelve event names.
//
// The first three cases mirror `agent.spec.ts:227-282`; the last pins the
// family's vocabulary against its declaration sites in `runtime-types.ts`.

///|
test "contains each listener failure and still reaches every later listener (agent.spec.ts:228)" {
  let (ctx, registry) = mount()
  let warnings : Array[String] = []
  let heard : Array[String] = []
  registry.set_warning_sink(fn(message) { warnings.push(message) })
  let agent = stub_agent(ctx, "event")
  let on_status = fn(run : (@agent.AgentStatus) -> Result[Unit, String]) {
    let _ = registry.on_notification(
      fn(_agent, notification) {
        match notification {
          @agent.Status(status) => run(status)
          _ => Ok(())
        }
      },
      ctx,
    )
  }
  on_status(fn(_status) { Err("sync listener") })
  on_status(fn(_status) { Err("async listener") })
  on_status(fn(status) {
    heard.push(status.label())
    Ok(())
  })
  @agent.agent_events(registry, agent).emit(@agent.Status(@agent.Running))
  assert_eq(heard, ["running"])
  assert_eq(warnings, [
    "agent event \"agent/status\" listener failed: sync listener", "agent event \"agent/status\" listener failed: async listener",
  ])
}

///|
test "dispatches serial listeners with the fused agent subject (agent.spec.ts:247)" {
  let (ctx, registry) = mount()
  let agent = stub_agent(ctx, "serial-event")
  let heard : Array[String] = []
  let _ = registry.on_serial(
    fn(subject, event) {
      match event {
        @agent.TurnStopping(turn, _) =>
          heard.push(subject.id().value + ":" + turn.to_string())
        @agent.Created(_) => ()
      }
      Ok(())
    },
    ctx,
  )
  let _ = @agent.agent_events(registry, agent).await_serial(
    @agent.TurnStopping(3, @agent.CancelSignal::new()),
  )
  assert_eq(heard, ["serial-event:3"])
}

///|
test "the subject handed to a listener is always the dispatching agent (agent.spec.ts:262)" {
  let (ctx, registry) = mount()
  let subject = stub_agent(ctx, "fused-subject")
  let heard : Array[Int] = []
  let _ = registry.on_notification(
    fn(agent, notification) {
      match notification {
        @agent.Status(_) => heard.push(agent.identity())
        _ => ()
      }
      Ok(())
    },
    ctx,
  )
  // TS pins this by smuggling a competing `agent` field into the payload; the
  // port's notification vocabulary has no such field, so the divergence the TS
  // test rules out is unrepresentable. What remains to state is that the
  // subject is whichever agent the dispatcher was built for — a sibling live at
  // the same time is never substituted, and a dispatcher that fused one global
  // subject would report the same id twice here.
  let other = stub_agent(ctx, "payload-agent")
  @agent.agent_events(registry, subject).emit(@agent.Status(@agent.Running))
  @agent.agent_events(registry, other).emit(@agent.Status(@agent.Idle))
  assert_eq(heard, [subject.identity(), other.identity()])
}

///|
test "the family declares twelve events across three dispatch modes (runtime-types.ts:245)" {
  let emit_names = [
    @agent.AgentNotification::Disposed,
    @agent.Status(@agent.Idle),
    @agent.InboxInserted(user_message("x")),
    @agent.InboxClaimed(user_message("x"), 1),
    @agent.InboxDiscarded(user_message("x")),
    @agent.AssistantStream(
      @agent.Start(@agent.StreamStartFrame::{
        attempt_id: @llm.llm_attempt_id("a"),
        revision: 1,
        turn: 1,
        step: 1,
      }),
    ),
    @agent.Error(1, 1, "boom"),
  ]
  let emit_expected = [
    "agent/disposed", "agent/status", "agent/inbox/inserted", "agent/inbox/claimed",
    "agent/inbox/discarded", "agent/assistant-stream", "agent/error",
  ]
  let mut index = 0
  for notification in emit_names {
    assert_eq(notification.event_name(), emit_expected[index])
    index = index + 1
  }
  assert_eq(
    @agent.AgentSerialEvent::Created(@agent.Startup).event_name(),
    "agent/created",
  )
  assert_eq(
    @agent.AgentSerialEvent::TurnStopping(1, @agent.CancelSignal::new()).event_name(),
    "agent/turn-stopping",
  )
}

///|
test "the three waterfall members dispatch under their declared names (runtime-types.ts:320)" {
  let (ctx, registry) = mount()
  let agent = stub_agent(ctx, "waterfall-names")
  // Each waterfall is a scope-filtered, subject-naming event: dispatching it
  // through a carrier keyed to a DIFFERENT subject is rejected, and the
  // rejection names the event that was rejected. The check only runs for a
  // declared event, so an undeclared or misspelled dispatch name returns `Ok`
  // and fails this test — which is what makes the three names assertable at
  // all.
  let key = @scope.ScopeKey::new()
  let scope = match @scope.create_scope(ctx, key) {
    Ok(scope) => scope
    Err(_) => abort("could not mint a scope")
  }
  let scoped = @agent.Agent::new(
    id=@session.session_id("waterfall-scoped"),
    session=stub_session("waterfall-scoped"),
    ctx=scope.ctx(),
  )
  let carrier = @agent.agent_carrier(scoped)
  let events = @agent.agent_events(registry, agent, carrier~)
  let signal = @agent.CancelSignal::new()
  let names : Array[String] = []
  let record = fn(name : String, rejection : Result[Unit, String]) {
    match rejection {
      Err(message) =>
        if message.contains(name) {
          names.push(name)
        } else {
          abort("the rejection did not name " + name + ": " + message)
        }
      Ok(_) => abort(name + " was accepted under a mismatched carrier")
    }
  }
  record(
    "agent/pre-step",
    match
      events.waterfall_pre_step(
        @agent.PreStepPayload::{
          turn: 1,
          step: 1,
          messages: [],
          signal,
          model_selection: test_model_selection(),
        },
        fn() {
          @agent.Enter(@agent.EnterStep::{
            messages: [],
            starts_request_series: false,
          })
        },
      ) {
      Ok(_) => Ok(())
      Err(message) => Err(message)
    },
  )
  record(
    "agent/request",
    match
      events.waterfall_request(
        @agent.RequestPayload::{ turn: 1, step: 1, signal, },
        fn() {
          @llm.LlmCallConfig::{
            provider: "p",
            model: "m",
            reasoning_effort: None,
            temperature: None,
            max_tokens: None,
            stop: None,
          }
        },
      ) {
      Ok(_) => Ok(())
      Err(message) => Err(message)
    },
  )
  record(
    "agent/request-error",
    match
      events.waterfall_request_error(
        @agent.RequestErrorPayload::{
          turn: 1,
          step: 1,
          provider: "p",
          failure: llm_failure("boom", "UNKNOWN"),
          retry_policy: None,
          signal,
        },
        fn() { None },
      ) {
      Ok(_) => Ok(())
      Err(message) => Err(message)
    },
  )
  assert_eq(names, ["agent/pre-step", "agent/request", "agent/request-error"])
  scope.dispose()
}
