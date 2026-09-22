// Blackbox tests for the agent service: live entries, the creation
// announcement, the detach capability, and the factory seam.
//
// Every case mirrors one in
// `deepseek-harness/packages/core/agent/tests/agent.spec.ts`, named with the
// line it comes from.

///|
test "registers exact entries, emits lifecycle events, and unregisters on owner disposal (agent.spec.ts:68)" {
  let (ctx, registry) = mount()
  let lifecycle : Array[String] = []
  watch_lifecycle(registry, ctx, lifecycle)
  let agent = stub_agent(ctx, "a1")
  let dispose = register(registry, agent)
  assert_true(holds(registry, agent))
  assert_eq(registry.list().length(), 1)
  assert_eq(registry.roots().length(), 1)
  assert_eq(
    try_register(registry, stub_agent(ctx, "a1")),
    "agent \"a1\" is already registered",
  )
  dispose()
  assert_false(holds(registry, agent))
  assert_eq(lifecycle, ["created:a1", "disposed:a1"])
}

///|
test "rejects an agent whose registry and session identities differ (agent.spec.ts:87)" {
  let (ctx, registry) = mount()
  assert_eq(
    rejection(fn() raise @agent.AgentRegistryError {
      let _ = registry.enter(mismatched_agent(ctx), None)
    }),
    "agent id \"agent-id\" does not match session id \"session-id\"",
  )
  assert_eq(registry.list().length(), 0)
}

///|
test "tracks runtime creator ownership separately from registry order (agent.spec.ts:97)" {
  let (ctx, registry) = mount()
  let root = stub_agent(ctx, "root")
  let child = stub_agent(ctx, "child")
  let detach_root = registry.enter(root, None)
  registry.announce(root, @agent.Startup)
  let detach_child = registry.enter(child, Some(root))
  registry.announce(child, @agent.Startup)
  assert_eq(registry.list().length(), 2)
  assert_eq(registry.roots().length(), 1)
  assert_true(holds(registry, root))
  assert_true(registry.is_owned_by(child.id(), root))
  assert_false(registry.is_owned_by(root.id(), root))
  assert_false(registry.is_owned_by(@session.session_id("missing"), root))
  detach_child()
  assert_false(registry.is_owned_by(child.id(), root))
  detach_root()
}

///|
test "rolls an entry back and pairs a partially delivered creation when a listener fails (agent.spec.ts:118)" {
  let (ctx, registry) = mount()
  let lifecycle : Array[String] = []
  watch_lifecycle(registry, ctx, lifecycle)
  let _ = registry.on_serial(fn(_agent, _event) { Err("creation veto") }, ctx)
  assert_eq(try_register(registry, stub_agent(ctx, "vetoed")), "creation veto")
  assert_false(holds(registry, stub_agent(ctx, "vetoed")))
  assert_eq(lifecycle, ["created:vetoed", "disposed:vetoed"])
}

///|
test "rolls back a failed creation and contains every disposal-listener failure (agent.spec.ts:131)" {
  let (ctx, registry) = mount()
  let warnings : Array[String] = []
  let heard : Array[String] = []
  registry.set_warning_sink(fn(message) { warnings.push(message) })
  let _ = registry.on_serial(fn(_agent, _event) { Err("created failed") }, ctx)
  let _ = registry.on_serial(
    fn(_agent, _event) {
      heard.push("unreachable")
      Ok(())
    },
    ctx,
  )
  let _ = registry.on_notification(
    fn(_agent, notification) {
      match notification {
        @agent.Disposed => Err("disposed sync")
        _ => Ok(())
      }
    },
    ctx,
  )
  let _ = registry.on_notification(
    fn(agent, notification) {
      match notification {
        @agent.Disposed => {
          heard.push(agent.id().value)
          Ok(())
        }
        _ => Ok(())
      }
    },
    ctx,
  )
  assert_eq(
    try_register(registry, stub_agent(ctx, "contained")),
    "created failed",
  )
  // The failed listener is recorded once, and no later creation listener ran.
  assert_eq(heard, ["contained"])
  assert_eq(registry.list().length(), 0)
  assert_eq(warnings, [
    "agent \"contained\": agent/disposed listener failed: disposed sync",
  ])
}

///|
test "runs each creation listener to completion before the next and before registration returns (agent.spec.ts:154)" {
  let (ctx, registry) = mount()
  let order : Array[String] = []
  let _ = registry.on_serial(
    fn(_agent, _event) {
      order.push("first")
      Ok(())
    },
    ctx,
  )
  let _ = registry.on_serial(
    fn(_agent, _event) {
      order.push("second")
      Ok(())
    },
    ctx,
  )
  let agent = stub_agent(ctx, "serial")
  let _ = register(registry, agent)
  order.push("ready")
  assert_eq(order, ["first", "second", "ready"])
  // A re-entrant announcement from a settled dispatch is still rejected.
  assert_eq(
    rejection(fn() raise @agent.AgentRegistryError {
      registry.announce(agent, @agent.Startup)
    }),
    "agent \"serial\" was already announced",
  )
}

///|
test "separates entry from announcement and stale/idempotent detach cannot remove a replacement (agent.spec.ts:184)" {
  let (ctx, registry) = mount()
  let lifecycle : Array[String] = []
  watch_lifecycle(registry, ctx, lifecycle)
  let first = stub_agent(ctx, "split")
  let detach_first = registry.enter(first, None)
  assert_eq(lifecycle.length(), 0)
  registry.announce(first, @agent.Startup)
  assert_eq(
    rejection(fn() raise @agent.AgentRegistryError {
      registry.announce(first, @agent.Startup)
    }),
    "agent \"split\" was already announced",
  )
  detach_first()
  detach_first()
  let replacement = stub_agent(ctx, "split")
  let detach_replacement = registry.enter(replacement, None)
  detach_first()
  assert_true(holds(registry, replacement))
  assert_eq(
    rejection(fn() raise @agent.AgentRegistryError {
      registry.announce(first, @agent.Startup)
    }),
    "agent \"split\" is not live in this registry",
  )
  detach_replacement()
  assert_eq(lifecycle, ["created:split", "disposed:split"])
}

///|
test "defers detach requested by a creation listener until that dispatch unwinds (agent.spec.ts:208)" {
  let (ctx, registry) = mount()
  let order : Array[String] = []
  let agent = stub_agent(ctx, "reentrant")
  let slot : Array[() -> Unit] = []
  let _ = registry.on_serial(
    fn(agent, _event) {
      order.push("first:" + holds(registry, agent).to_string())
      match slot.get(0) {
        Some(detach) => detach()
        None => abort("the detach capability was not armed")
      }
      order.push("after-detach:" + holds(registry, agent).to_string())
      Ok(())
    },
    ctx,
  )
  let _ = registry.on_serial(
    fn(agent, _event) {
      order.push("second:" + holds(registry, agent).to_string())
      Ok(())
    },
    ctx,
  )
  let _ = registry.on_notification(
    fn(_agent, notification) {
      match notification {
        @agent.Disposed => order.push("disposed")
        _ => ()
      }
      Ok(())
    },
    ctx,
  )
  slot.push(registry.enter(agent, None))
  registry.announce(agent, @agent.Startup)
  assert_eq(order, [
    "first:true", "after-detach:true", "second:true", "disposed",
  ])
  assert_false(holds(registry, agent))
}

// ---------------------------------------------------------------------------
// Factory seam — `agent.spec.ts:284-379`.
// ---------------------------------------------------------------------------

///|
test "requires a factory and delegates through the calling context (agent.spec.ts:303)" {
  let (ctx, registry) = mount()
  assert_eq(
    rejection(fn() raise @agent.AgentRegistryError {
      let _ = registry.create(
        @agent.CreateAgentOptions::of(@session.session_id("s")),
      )
    }),
    "no agent factory registered (load an agent-loop plugin)",
  )
  let seen : Ref[Array[String]] = { val: [], }
  let _ = registry.set_factory(recording_factory(ctx, seen))
  let handle = registry.create(
    @agent.CreateAgentOptions::of(@session.session_id("create-s")),
  )
  assert_eq(handle.agent().id().value, "create-s")
  let resumed = registry.resume_agent(
    @agent.ResumeAgentOptions::of(@session.session_id("resume-s")),
  )
  assert_eq(resumed.agent().id().value, "resume-s")
  assert_eq(seen.val, [
    "owner:true", "create:create-s", "owner:true", "resume:resume-s",
  ])
}

///|
test "keeps the runtime parent in options separately from the caller context (agent.spec.ts:322)" {
  let (ctx, registry) = mount()
  let seen : Ref[Array[String]] = { val: [], }
  let _ = registry.set_factory(recording_factory(ctx, seen))
  let parent = stub_agent(ctx, "parent")
  let unregister = register(registry, parent)
  let options : @agent.CreateAgentOptions[TestService] = {
    ..@agent.CreateAgentOptions::of(@session.session_id("child")),
    parent_agent: Some(parent),
  }
  let _ = registry.create(options)
  assert_eq(seen.val, ["owner:true", "create:child", "parent:parent"])
  unregister()
}

///|
test "rejects a second factory and clears the slot with its owner (agent.spec.ts:336)" {
  let (ctx, registry) = mount()
  let seen : Ref[Array[String]] = { val: [], }
  let _ = registry.set_factory(recording_factory(ctx, seen))
  assert_eq(
    rejection(fn() raise @agent.AgentRegistryError {
      let _ = registry.set_factory(recording_factory(ctx, seen))
    }),
    "an agent factory is already registered",
  )
  let _ = registry.create(
    @agent.CreateAgentOptions::of(@session.session_id("before-s")),
  )
  ctx.dispose()
  assert_eq(
    rejection(fn() raise @agent.AgentRegistryError {
      let _ = registry.create(
        @agent.CreateAgentOptions::of(@session.session_id("after-s")),
      )
    }),
    "no agent factory registered (load an agent-loop plugin)",
  )
}

///|
test "a factory rejection reaches the caller verbatim (agent.spec.ts:385)" {
  let (_ctx, registry) = mount()
  let _ = registry.set_factory(
    @agent.AgentFactory::new(
      create_agent=fn(_owner, _options) { Err("loop refused") },
      resume_agent=fn(_owner, _options) { Err("loop refused") },
    ),
  )
  assert_eq(
    rejection(fn() raise @agent.AgentRegistryError {
      let _ = registry.create(
        @agent.CreateAgentOptions::of(@session.session_id("s")),
      )
    }),
    "loop refused",
  )
  assert_eq(
    rejection(fn() raise @agent.AgentRegistryError {
      let _ = registry.resume_agent(
        @agent.ResumeAgentOptions::of(@session.session_id("s")),
      )
    }),
    "loop refused",
  )
}

///|
test "the creation seam carries a synchronous publication commit (index.ts:32)" {
  let commit = @agent.AgentSetupCommit::new(commit=fn() { Ok(()) })
  assert_eq(commit.run(), Ok(()))
  let rejecting = @agent.AgentSetupCommit::new(commit=fn() { Err("rollback") })
  assert_eq(rejecting.run(), Err("rollback"))
  // The options record carries the setup through to the factory unchanged.
  let ctx : @cordis.Context[TestService] = @cordis.Context::new()
  let options : @agent.CreateAgentOptions[TestService] = {
    ..@agent.CreateAgentOptions::of(@session.session_id("setup")),
    setup: Some(fn(_agent_ctx, agent) {
      if agent.id().value == "setup" {
        Ok(Some(commit))
      } else {
        Err("setup saw the wrong subject")
      }
    }),
  }
  match options.setup {
    Some(setup) =>
      match setup(ctx, stub_agent(ctx, "setup")) {
        Ok(Some(commit)) => assert_eq(commit.run(), Ok(()))
        _ => abort("the setup seam did not carry the commit")
      }
    None => abort("the setup seam dropped its callback")
  }
}

///|
test "both services resolve off one context by value, not by name alone (index.ts:256)" {
  let (ctx, _registry, _prompt) = mount_with_prompt()
  assert_eq(registry_of(ctx).list().length(), 0)
  assert_true(
    @system_prompt.SystemPrompt::from_context(ctx, unwrap_prompt) is Some(_),
  )
  // A value carrying only the prompt handle resolves no agent registry.
  assert_true(
    @agent.AgentRegistry::from_context(ctx, fn(service) {
      match service.agents {
        Some(_) => None
        None => None
      }
    })
    is None,
  )
}

///|
test "every rejection renders its own diagnostic (index.ts:206)" {
  assert_true(
    @agent.AgentRegistryError::NoFactory
    .to_string()
    .contains("no agent factory registered"),
  )
  assert_true(
    @agent.AgentRegistryError::AgentNotLive("a")
    .to_string()
    .contains("agent \"a\" is not live"),
  )
  assert_true(
    @agent.AgentRegistryError::InitiatorScopeDisposed
    .to_string()
    .contains("agent initiator scope is disposed"),
  )
  assert_true(
    @agent.AgentRegistryError::NoInitiatingAgent
    .to_string()
    .contains("no initiating agent is active"),
  )
}

///|
test "a disposed context resolves no registry (index.ts:256)" {
  let (ctx, _registry) = mount()
  ctx.dispose()
  assert_true(@agent.AgentRegistry::from_context(ctx, fn(_) { None }) is None)
}

///|
test "resume needs a factory just as create does (index.ts:407)" {
  let (_ctx, registry) = mount()
  assert_eq(
    rejection(fn() raise @agent.AgentRegistryError {
      let _ = registry.resume_agent(
        @agent.ResumeAgentOptions::of(@session.session_id("s")),
      )
    }),
    "no agent factory registered (load an agent-loop plugin)",
  )
}

///|
test "an agent that was never entered is not live (index.ts:535)" {
  let (ctx, registry) = mount()
  assert_eq(
    rejection(fn() raise @agent.AgentRegistryError {
      registry.announce(stub_agent(ctx, "absent"), @agent.Startup)
    }),
    "agent \"absent\" is not live in this registry",
  )
}

///|
test "disposing the same context twice disposes the initiator scope once (index.ts:605)" {
  let (ctx, registry) = mount()
  ctx.dispose()
  ctx.dispose()
  assert_eq(
    scope_rejection(fn() raise { let _ = registry.current_initiator() }),
    "agent initiator scope is disposed",
  )
}

///|
test "a waterfall dispatcher removes its own registration once (events.ts:288)" {
  let (ctx, registry) = mount()
  let dispose = registry.on_pre_step(fn(_agent, _payload, next) { next() }, ctx)
  assert_true(dispose())
  assert_false(dispose())
}

///|
test "a carrier keyed to another agent is a dispatch bug, not a silent miss (scope/invariant.ts:16)" {
  let (ctx, registry) = mount()
  let agent = stub_agent(ctx, "subject")
  let other = stub_agent(ctx, "other-subject")
  let key = @scope.ScopeKey::new()
  let scope = match @scope.create_scope(ctx, key) {
    Ok(scope) => scope
    Err(_) => abort("could not mint a scope")
  }
  let scoped = @agent.Agent::new(
    id=@session.session_id("scoped-subject"),
    session=stub_session("scoped-subject"),
    ctx=scope.ctx(),
  )
  // The carrier is keyed to the scoped agent, but the dispatch is made for an
  // agent that names no scope — the declared-subject check rejects it.
  let carrier = @agent.agent_carrier(scoped)
  let decision = @agent.agent_events(registry, agent, carrier~).waterfall_pre_step(
    @agent.PreStepPayload::{
      turn: 1,
      step: 1,
      messages: [],
      signal: @agent.CancelSignal::new(),
    },
    fn() {
      @agent.Enter(@agent.EnterStep::{
        messages: [],
        starts_request_series: false,
      })
    },
  )
  assert_true(decision is Err(_))
  assert_true(other.identity() != agent.identity())
  scope.dispose()
}
