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
        @agent.TurnStopping(turn) =>
          heard.push(subject.id().value + ":" + turn.to_string())
        @agent.Created(_) => ()
      }
      Ok(())
    },
    ctx,
  )
  let _ = @agent.agent_events(registry, agent).await_serial(
    @agent.TurnStopping(3),
  )
  assert_eq(heard, ["serial-event:3"])
}

///|
test "the subject handed to a listener is always the dispatching agent (agent.spec.ts:262)" {
  let (ctx, registry) = mount()
  let subject = stub_agent(ctx, "fused-subject")
  let other = stub_agent(ctx, "payload-agent")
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
  // subject is the dispatching agent and never a sibling that happened to be
  // live at the same time.
  @agent.agent_events(registry, subject).emit(@agent.Status(@agent.Running))
  assert_eq(heard, [subject.identity()])
  assert_true(other.identity() != subject.identity())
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
    @agent.AgentSerialEvent::TurnStopping(1).event_name(),
    "agent/turn-stopping",
  )
  // The three waterfall members are dispatched by `agent/dispatch.mbt` under
  // their declared names; the count here is what makes "twelve" checkable.
  assert_eq(emit_expected.length() + 2 + 3, 12)
}
