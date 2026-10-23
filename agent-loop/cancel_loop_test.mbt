// Cancellation and creation-source edges at the service boundary.
//
// Ported from deepseek-harness `tests/cancel.spec.ts` (1065 lines),
// `tests/interception.spec.ts` (813 lines) and `tests/loop.spec.ts` (1833
// lines). Only the cases a synchronous driver can reach are here: the mid-turn
// aborts that the specs land through a timer or a microtask window have no
// subject in this port (`loop.mbt` file header states the same degradation),
// and the ones that land through a *listener* are reachable and are ported
// below.

///|
/// Install a listener that cancels the agent from its assistant-stream frames.
///
/// The listener type is `(Agent[V], AgentNotification) -> Result[Unit, String]`
/// (`agent/events.mbt:117`), so it cannot declare `raise`; the `try`/`catch`
/// contains the failure `ReactLoopAgent::cancel` declares and leaves the
/// notification contained, exactly as the bus's own policy requires.
/// Source: `cancel.spec.ts:531-535` — `ctx.on('agent/assistant-stream', …)`,
/// inside the case at `:520`.
/// calling `agent.cancel({ kind: 'user' })`.
fn loop_cancel_on_frame(
  harness : LoopHarness,
  agent : @agent.Agent[AgentLoopHost],
  when : (@llm.StreamChunk) -> Bool,
) -> Unit {
  let _ = harness.agents.on_notification(
    fn(_subject, notification) {
      match notification {
        @agent.AssistantStream(@agent.Chunk(frame)) =>
          if when(frame.chunk) {
            (agent.driver().cancel)(
              @session.User,
              @agent.CancelOptions::discard_inbox(),
            ) catch {
              _ => ()
            }
          }
        _ => ()
      }
      Ok(())
    },
    agent.ctx(),
  )
}

///|
/// Source: `cancel.spec.ts:60` — "cancel() on an idle agent with nothing queued
/// is a no-op; the next prompt runs (F2 leak guard)".
test "cancel on an idle agent with nothing queued is a no-op (cancel.spec.ts:60)" {
  let harness = loop_harness()
  let agent = loop_create(harness, "idle-cancel", options=mock_options())
  (agent.driver().cancel)(@session.User, @agent.CancelOptions::discard_inbox())
  harness.llm.push(text_response("still here"))
  loop_followup(harness, agent, "go")
  assert_eq(turn_end_reason(agent.session()), Some(@session.Completed))
  assert_eq(driver_roles(agent.session()), ["system", "user", "assistant"])
}

///|
/// Source: `cancel.spec.ts:484` — "cancel mid-stream finalizes the streamed
/// prefix onto the surface". The prefix the attempt had already produced is
/// committed as an interrupted assistant message, and the turn closes aborted.
test "cancel mid-stream finalizes the streamed prefix onto the surface (cancel.spec.ts:484)" {
  let harness = loop_harness()
  let agent = loop_create(harness, "mid-stream", options=mock_options())
  loop_cancel_on_frame(harness, agent, fn(chunk) {
    match chunk {
      @llm.TextDelta(_, _) => true
      _ => false
    }
  })
  harness.llm.push([
    @llm.BlockStart(0, TextT),
    @llm.TextDelta(0, "half a thought"),
  ])
  loop_followup(harness, agent, "go")
  let messages = assistant_messages(agent.session())
  assert_eq(messages.length(), 1)
  assert_true(messages[0].interrupted)
  assert_eq(first_text(messages[0].message), Some("half a thought"))
  assert_eq(agent.status(), @agent.Idle)
  assert_true(
    match turn_end_reason(agent.session()) {
      Some(@session.Aborted(@session.Cause(@session.User))) => true
      _ => false
    },
  )
}

///|
/// Source: `interception.spec.ts:561` — "fires once with source 'startup' for a
/// fresh create, before the first turn".
test "announces a fresh create once with source startup (interception.spec.ts:561)" {
  let harness = loop_harness()
  let sources : Array[@agent.SessionStartSource] = []
  let _ = harness.agents.on_serial(
    fn(_agent, event) {
      match event {
        @agent.Created(source) => sources.push(source)
        @agent.TurnStopping(_, _) => ()
      }
      Ok(())
    },
    harness.ctx,
  )
  let agent = loop_create(harness, "announced", options=mock_options())
  assert_eq(sources, [@agent.Startup])
  harness.llm.push(text_response("hello"))
  loop_followup(harness, agent, "go")
  // The turn does not announce again: the creation edge is `agent/created`.
  assert_eq(sources, [@agent.Startup])
}

///|
/// Source: `interception.spec.ts:577` — "a creation listener can inject context
/// the first request sees". The listener runs before the first turn, so what it
/// stages through the inbox reaches the first admitted step.
test "a creation listener can inject context the first request sees (interception.spec.ts:577)" {
  let harness = loop_harness()
  let _ = harness.agents.on_serial(
    fn(agent, event) {
      match event {
        @agent.Created(_) =>
          (agent.driver().inject)(user_message("[preset context]")) catch {
            _ => ()
          }
        @agent.TurnStopping(_, _) => ()
      }
      Ok(())
    },
    harness.ctx,
  )
  let agent = loop_create(harness, "creation-context", options=mock_options())
  harness.llm.push(text_response("hello"))
  loop_followup(harness, agent, "go")
  let seen = harness.llm.seen()
  assert_eq(seen.length(), 1)
  // The injected context travelled with the first request: system, user prompt,
  // and the plugin context the creation listener staged.
  assert_eq(seen[0].message_count, 3)
}

///|
/// Source: `loop.spec.ts:1808` — "replays a session log into an identical
/// derived history". A second loop instance resumed on the first one's durable
/// log derives the same conversation.
test "replays a session log into an identical derived history (loop.spec.ts:1808)" {
  let backend = FakePersistence::new()
  let first = loop_harness(persistence=backend.backend())
  let agent = loop_create(first, "replayed", options=mock_options())
  first.llm.push(text_response("hello"))
  loop_followup(first, agent, "go")
  let id = loop_agent_id("replayed")
  let durable = backend.events("replayed")
  // The live turn's events are the backend's to route (`index.ts:671-672`), so
  // seed the second instance with the *session's* own log instead.
  let stored = durable_events(first.sessions, id)
  assert_true(stored.length() >= durable.length())
  let second_backend = FakePersistence::new()
  let header = match first.sessions.get(id) {
    Some(session) => session.header
    None => abort("the first loop lost its session")
  }
  second_backend.seed(
    id,
    header,
    @session.session_log_offset(0).unwrap(),
    stored,
  )
  let second = loop_harness(persistence=second_backend.backend())
  let resumed = second.agents.resume_agent(@agent.ResumeAgentOptions::of(id))
  let replayed = resumed.agent().session()
  assert_eq(driver_roles(replayed), ["system", "user", "assistant"])
  // The derived history is the replayed one, message for message, in the parts
  // a log carries: role, order, and text.
  assert_eq(
    message_texts(replayed.derive_messages()),
    message_texts(agent.session().derive_messages()),
  )
  assert_eq(
    event_types(replayed).length(),
    event_types(agent.session()).length() + 1,
  )
}

///|
/// The role and text of every message, in order — the part of a derivation a
/// session log decides.
fn message_texts(messages : Array[@llm.Message]) -> Array[String] {
  messages.map(fn(message) {
    let text = match first_text(message) {
      Some(text) => text
      None => ""
    }
    match message.role {
      System => "system:" + text
      Developer => "developer:" + text
      User => "user:" + text
      Assistant => "assistant:" + text
      Tool => "tool:" + text
    }
  })
}

///|
/// Count the `agent/error` notifications one run produced.
fn error_notifications(harness : LoopHarness) -> Int {
  let mut count = 0
  for notification in harness.notes {
    match notification {
      @agent.Error(_, _, _) => count = count + 1
      _ => ()
    }
  }
  count
}

///|
/// Source: `agent.ts:323-326` — the cancellation branch assigns the aborted
/// ending and does `throw error` **without** `throwError`, so a cancelled turn
/// emits no `agent/error`; only a real failure does (`:327-336`). The port's
/// single `Err` arm used to call `throw_error` for both, which made every
/// cancellation look like a failure to listeners.
test "a cancelled turn reports no agent/error (agent.ts:324)" {
  let harness = loop_harness()
  let agent = loop_create(harness, "cancel-quiet", options=mock_options())
  loop_cancel_on_frame(harness, agent, fn(chunk) {
    match chunk {
      @llm.TextDelta(_, _) => true
      _ => false
    }
  })
  harness.llm.push([
    @llm.BlockStart(0, TextT),
    @llm.TextDelta(0, "half a thought"),
  ])
  loop_followup(harness, agent, "go")
  assert_true(
    match turn_end_reason(agent.session()) {
      Some(@session.Aborted(_)) => true
      _ => false
    },
  )
  assert_eq(error_notifications(harness), 0)
}

///|
/// Source: `agent.ts:327-336` — the other half of the same branch: a failure
/// that is *not* an abort assigns the error ending and reports through
/// `throwError`, which emits exactly one `agent/error` before rethrowing. This
/// case is the guard on the case above: without it, "no notification" could be
/// satisfied by a port that never emits one at all.
test "a failed turn reports one agent/error (agent.ts:327)" {
  let raising : @agent_loop.LlmSeam = {
    prepare_call: fn(_config, _signal, _configure) { Ok(None) },
    stream: fn(_request) raise {
      raise @llm.harness_error("the model seam failed", "UNKNOWN")
    },
  }
  let harness = loop_harness(llm_seam=raising)
  let agent = loop_create(harness, "failure-loud", options=mock_options())
  loop_followup(harness, agent, "go")
  assert_true(
    match turn_end_reason(agent.session()) {
      Some(@session.Error(_)) => true
      _ => false
    },
  )
  assert_eq(error_notifications(harness), 1)
  // The driver contains the failure: the loop keeps serving turns.
  assert_eq(agent.status(), @agent.Idle)
}
