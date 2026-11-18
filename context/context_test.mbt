// Blackbox tests for the request-context plugins.
//
// Ported from deepseek-harness `packages/context/time-context/tests/*` and
// `tmux-context/tests/*`, reduced to the synchronous surface: the duration
// formatting, the browser-zone rendering, the pre-step injection and its
// refresh gating, the projection folding, and the tmux change suppression.

///|
/// The mounted host services.
struct Fixture {
  ctx : @cordis.Context[Unit]
  agents : @agent.AgentRegistry[Unit]
  projections : @session_projection.SessionProjectionRegistry[Unit]
}

///|
/// The shared wall clock: both the session log and the context read it,
/// so committed injection times and fresh readings agree.
let shared_clock : Ref[Int64] = { val: 0L, }

///|
/// Mount the host services with one live agent over a fresh session.
fn mount() -> Fixture {
  let ctx : @cordis.Context[Unit] = @cordis.Context::new()
  shared_clock.val = 0L
  @context.set_context_clock(fn() { shared_clock.val })
  let sessions = @session.SessionStore::new(clock=fn() { shared_clock.val })
  let agents = @agent.AgentRegistry::new(ctx)
  let session = sessions.create(
    id=@session.session_id("owner"),
    options=@session.Created({
      seed: None,
      inherited_event_count: None,
      meta: Some({
        cwd: None,
        parent_session: None,
        created_at: None,
        is_seeded: None,
        origin: None,
        delegation_depth: None,
        agent_preset: None,
      }),
    }),
  ) catch {
    error => abort("session rejected: " + error.message())
  }
  let agent = @agent.Agent::new(id=session.id(), session~, ctx~)
  let _detach = agents.enter(agent, None) catch {
    error => abort("enter rejected: " + error.message())
  }
  agents.announce(agent, @agent.Startup) catch {
    error => abort("announce rejected: " + error.message())
  }
  let projections = @session_projection.SessionProjectionRegistry::new(
    ctx, sessions,
  )
  { ctx, agents, projections, }
}

///|
/// Run one pre-step through the registry's dispatch, the port's stand-in
/// for the loop's waterfall: it walks the registered listeners around a
/// default decision.
fn run_pre_step(
  fixture : Fixture,
  turn : Int,
  step : Int,
) -> @agent.PreStepDecision {
  let agent = match fixture.agents.get(@session.session_id("owner")) {
    Some(agent) => agent
    None => abort("no agent")
  }
  @agent.agent_events(fixture.agents, agent)
  .waterfall_pre_step(
    {
      turn,
      step,
      messages: [],
      signal: @agent.CancelSignal::new(),
      model_selection: {
        provider: "test",
        model: "test",
        reasoning_effort: None,
      },
    },
    fn() { @agent.Enter({ messages: [], starts_request_series: true, }) },
  )
  .unwrap_or(@agent.Reject)
}

///|
/// The text of the first injected message of a decision.
fn first_injection_text(decision : @agent.PreStepDecision) -> String? {
  match decision {
    Reject => None
    Enter(enter) => {
      if enter.messages.length() == 0 {
        return None
      }
      let first_message = enter.messages[0]
      match first_message.content[0] {
        @llm.Text(block) => Some(block.text)
        _ => None
      }
    }
  }
}

///|
test "duration formatting and browser-zone rendering" {
  assert_eq(@context.format_duration(0L), "0s")
  assert_eq(@context.format_duration(59_999L), "59s")
  assert_eq(@context.format_duration(60_000L), "1m 0s")
  assert_eq(@context.format_duration(3_723_000L), "1h 2m 3s")
  assert_eq(@context.format_duration(900_610_00L), "1d 1h 1m 1s")
  // A backward reading clamps to zero.
  assert_eq(@context.format_duration(-5L), "0s")
  // The browser-zone vocabulary.
  assert_eq(
    @context.render_browser_time_zone_context(@context.Resolved("UTC")),
    "Browser time zone for this request: UTC. Interpret otherwise-unqualified dates and times in this zone.",
  )
  assert_eq(
    @context.render_browser_time_zone_context(@context.Missing),
    "Browser time zone for this request: unavailable. Ask the user to clarify otherwise-unqualified dates and times.",
  )
  // The derivation deduplicates and sorts.
  assert_eq(
    @context.derive_browser_time_zone_context(["UTC", "Asia/Shanghai", "UTC"]),
    @context.Mixed(["Asia/Shanghai", "UTC"]),
  )
  assert_eq(@context.derive_browser_time_zone_context([]), @context.Missing)
}

///|
test "the first step injects a time reading and later steps refresh-gate" {
  let fixture = mount()
  let dispose = match
    @context.install_time_context(
      fixture.ctx,
      projections=fixture.projections,
      agents=fixture.agents,
    ) {
    Ok(dispose) => dispose
    Err(message) => abort("install rejected: " + message)
  }
  shared_clock.val = 1_000_000L
  let first = run_pre_step(fixture, 1, 1)
  let text = match first_injection_text(first) {
    Some(text) => text
    None => fail("the first step must inject a reading")
  }
  assert_true(text.has_prefix("Time sampled while preparing turn 1, step 1: "))
  assert_true(text.contains("Browser time zone for this request: unavailable."))
  assert_true(
    text.contains(
      "Elapsed since the preceding model-visible message: unavailable.",
    ),
  )
  // The second turn's first step is within the refresh floor: no new
  // injection... but nothing was committed to the session, so the
  // projection never advanced and the injection repeats. Commit the
  // injection to observe the gate.
  let agent = match fixture.agents.get(@session.session_id("owner")) {
    Some(agent) => agent
    None => abort("no agent")
  }
  match first {
    Reject => fail("first decision must enter")
    Enter(enter) =>
      for message in enter.messages {
        let _ = agent.session.append(
          @session.UserMessage(message),
          surface_op=@session.Append,
        ) catch {
          error => abort("commit rejected: " + error.message())
        }
      }
  }
  // The committed injection folds the projection; within the floor the
  // next first step injects nothing.
  shared_clock.val = 1_001_000L
  let gated = run_pre_step(fixture, 2, 1)
  assert_eq(first_injection_text(gated), None)
  // Past the floor, a fresh reading names the elapsed since the injection.
  shared_clock.val = 2_000_000L
  let refreshed = run_pre_step(fixture, 3, 1)
  let refreshed_text = match first_injection_text(refreshed) {
    Some(text) => text
    None => fail("past the floor a fresh reading must inject")
  }
  assert_true(
    refreshed_text.contains(
      "Elapsed since the preceding model-visible message: 16m 40s.",
    ),
  )
  let _ = dispose()
}

///|
test "tmux location injects once per state and suppresses unchanged" {
  let fixture = mount()
  let readings : Array[@context.TmuxLocation] = []
  let dispose = match
    @context.install_tmux_context(
      fixture.ctx,
      projections=fixture.projections,
      agents=fixture.agents,
      source=fn() {
        if readings.length() == 0 {
          return Ok(None)
        }
        Ok(Some(readings[0]))
      },
    ) {
    Ok(dispose) => dispose
    Err(message) => abort("install rejected: " + message)
  }
  let location : @context.TmuxLocation = {
    session_name: "main",
    window_index: "0",
    window_name: "edit",
    pane_index: "1",
    pane_id: "%3",
    window_active: "1",
    pane_active: "1",
    window_layout: "bd62,80x23,0,0,0",
  }
  readings.push(location)
  let first = run_pre_step(fixture, 1, 1)
  let text = match first_injection_text(first) {
    Some(text) => text
    None => fail("the first step must inject the location")
  }
  assert_eq(text, @context.render_reading(location, 1))
  // The stable state renderer is the suppression key.
  assert_eq(
    @context.render_state(location),
    "session main, window 0 \"edit\", pane 1 %3\nwindow active=1, pane active=1, layout bd62,80x23,0,0,0",
  )
  // Commit the injection; an unchanged state suppresses the next one.
  let agent = match fixture.agents.get(@session.session_id("owner")) {
    Some(agent) => agent
    None => abort("no agent")
  }
  match first {
    Reject => fail("first decision must enter")
    Enter(enter) =>
      for message in enter.messages {
        let _ = agent.session.append(
          @session.UserMessage(message),
          surface_op=@session.Append,
        ) catch {
          error => abort("commit rejected: " + error.message())
        }
      }
  }
  let suppressed = run_pre_step(fixture, 2, 1)
  assert_eq(first_injection_text(suppressed), None)
  // A changed layout re-injects.
  let moved : @context.TmuxLocation = {
    ..location,
    window_layout: "bd62,80x23,0,0,1",
  }
  readings.push(moved)
  let _ = readings.remove(0)
  let changed = run_pre_step(fixture, 3, 1)
  assert_eq(
    first_injection_text(changed),
    Some(@context.render_reading(moved, 3)),
  )
  // A failed query injects nothing.
  let _ = readings.remove(0)
  let failed = run_pre_step(fixture, 4, 1)
  assert_eq(first_injection_text(failed), None)
  let _ = dispose()
}

///|
test "an invalid refresh interval is rejected at install" {
  let fixture = mount()
  match
    @context.install_time_context(
      fixture.ctx,
      projections=fixture.projections,
      agents=fixture.agents,
      refresh_interval_ms=-1L,
    ) {
    Ok(_) => fail("a negative interval must be rejected")
    Err(message) =>
      assert_eq(
        message, "time-context: refreshIntervalMs must be a non-negative safe integer, got -1",
      )
  }
  match
    @context.install_tmux_context(
      fixture.ctx,
      projections=fixture.projections,
      agents=fixture.agents,
      source=fn() { Ok(None) },
      refresh_interval_ms=-1L,
    ) {
    Ok(_) => fail("a negative interval must be rejected")
    Err(message) =>
      assert_eq(
        message, "tmux-context: refreshIntervalMs must be a non-negative safe integer, got -1",
      )
  }
}
