// Blackbox tests for the agent service: live entries, the creation
// announcement, the detach capability, and the factory seam.
//
// Every case mirrors one in
// `deepseek-harness/packages/core/agent/tests/agent.spec.ts`, named with the
// line it comes from. A case resting on a source contract that spec does not
// cover names the source line instead, and says so.
//
// # Cases of that spec that are NOT ported, and why
//
//   :42  `contributes Agent lookup and scoped Context providers while Typert is
//        live` — the typert registry is not a delivered package and nothing in
//        this stage resolves through it (`agent/registry.mbt`, "The typert
//        registration is not ported").
//   :279 `exposes the closed typed cancellation cause at the Agent seam` — a
//        PURE TYPE-LEVEL case: its whole body is
//        `expectTypeOf<Parameters<Agent['cancel']>[0]>().toEqualTypeOf<AgentCancelCause>()`,
//        asserting that the seam accepts exactly the closed cancellation-cause
//        union and nothing wider. MoonBit has no type-level assertion surface,
//        and the property the case guards is carried by the type checker rather
//        than testable at run time: `AgentDriver.cancel` takes
//        `@session.AgentCancelCause`, the same closed enum the session package
//        declares, so a caller cannot pass a different cause at all. The
//        runtime half of the seam — that an agent built with a driver record
//        accepts the cause and the options and returns — is exercised in
//        `registration_test.mbt` ("the driver record of a composed agent is the
//        one it was built with"). Note that `agent_test.mbt` deliberately does
//        NOT call it: its unattached-driver case states why the five loop-owned
//        action seams have no observable to assert against there.
//   :348 `canonicalizes an already traced Service before tracing it for the
//        caller` — the delivered `Service` carries no tracker to defeat, and
//        the caller's context is handed to the factory explicitly
//        (`agent/registry.mbt`, "`getTraceable` re-tracing is not ported").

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
  // The rollback left no entry: the id reads back empty, and — the part that
  // could fail — re-entering that same id is ACCEPTED, where a surviving entry
  // would be rejected as already registered.
  assert_true(registry.get(@session.session_id("vetoed")) is None)
  assert_eq(registry.list().length(), 0)
  let detach = registry.enter(stub_agent(ctx, "vetoed"), None)
  assert_eq(registry.list().length(), 1)
  detach()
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
test "a factory rejection reaches the caller verbatim (index.ts:388, :407)" {
  // No native spec case: `agent.spec.ts` covers the delegated call
  // (`:303`-`:334`) and the `Err` arm of the factory seam is not among its
  // cases. The contract is the source's — `create` and `resume` return whatever
  // the factory's promise rejects with (`index.ts:397`, `:412`), and the port's
  // `FactoryFailed` carries that message unchanged.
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
test "both services resolve off one context, and each resolves its own (index.ts:256)" {
  let (ctx, registry, _prompt) = mount_with_prompt()
  assert_true(
    @system_prompt.SystemPrompt::from_context(ctx, unwrap_prompt) is Some(_),
  )
  // The resolved handle IS the mounted registry, not a copy: what it registers,
  // the original sees. A resolution that minted or swapped a registry fails
  // here.
  match @agent.AgentRegistry::from_context(ctx, unwrap_agents) {
    Some(resolved) => {
      let agent = stub_agent(ctx, "resolved")
      let _ = resolved.register_agent(agent)
      assert_eq(registry.list().length(), 1)
      assert_true(holds(registry, agent))
      // `registry_of` is the port's `ctx.agents`, and it too must resolve the
      // mounted registry rather than a fresh one.
      assert_eq(registry_of(ctx).list().length(), 1)
    }
    None => abort("the agents service did not resolve")
  }
  // A context that never held either service resolves neither.
  let bare : @cordis.Context[TestService] = @cordis.Context::new()
  assert_true(@agent.AgentRegistry::from_context(bare, unwrap_agents) is None)
  assert_true(
    @system_prompt.SystemPrompt::from_context(bare, unwrap_prompt) is None,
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
  // The same resolution succeeds while the service is live, so the assertion
  // below discriminates disposal rather than a permanently rejecting unwrap.
  assert_true(@agent.AgentRegistry::from_context(ctx, unwrap_agents) is Some(_))
  ctx.dispose()
  assert_true(@agent.AgentRegistry::from_context(ctx, unwrap_agents) is None)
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
      model_selection: test_model_selection(),
    },
    fn() {
      @agent.Enter(@agent.EnterStep::{
        messages: [],
        starts_request_series: false,
      })
    },
  )
  assert_true(decision is Err(_))
  assert_true(
    match decision {
      Err(message) => message.contains("agent/pre-step")
      Ok(_) => false
    },
  )
  scope.dispose()
}
