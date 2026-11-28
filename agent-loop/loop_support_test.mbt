// Shared fixtures for the loop-level `agent-loop` suites.
//
// The loop-level specs build their harness out of the pieces the driver suite
// already has — a live Cordis graph, a scripted model, real sessions — plus the
// `AgentLoop` service itself, which is what this file adds. `ScriptedLlm`,
// `DriverRequest`, `text_response`, `tool_response`, `max_tokens_response`,
// `user_message`, `mock_options`, `event_types`, `turn_end_reason` and
// `roles` live in `agent_test.mbt`/`support_test.mbt` and are reused verbatim
// so the two suites observe the same facts the same way.

///|
/// The host's service vocabulary for a loop test, so every context lookup the
/// loop and its driver perform resolves.
///
/// `Persist` carries the seam as well as the handle: `AgentLoop` reads the
/// service by name (`persistence.mbt:session_persistence_service`) and the
/// script must be able to hand back the same backend instance the test holds.
enum AgentLoopHost {
  Prompt(@system_prompt.SystemPrompt[AgentLoopHost])
  Tools(@tools.ToolRuntime[AgentLoopHost])
  Loop(@agent_loop.AgentLoop[AgentLoopHost])
  Persist(@agent_loop.SessionPersistence)
  Identities(@agent_loop.ConfiguredAgentIdentities)
}

///|
/// Everything one loop-level test reads back.
struct LoopHarness {
  ctx : @cordis.Context[AgentLoopHost]
  llm : ScriptedLlm
  service : @agent_loop.AgentLoop[AgentLoopHost]
  agents : @agent.AgentRegistry[AgentLoopHost]
  sessions : @session.SessionStore
  projections : @session_projection.SessionProjectionRegistry[AgentLoopHost]
  tools : @tools.ToolRuntime[AgentLoopHost]
  notes : Array[@agent.AgentNotification]
  warnings : Array[String]
}

///|
/// The `systemPrompt` handle a loop-test context holds.
fn host_prompt_of(
  ctx : @cordis.Context[AgentLoopHost],
) -> @system_prompt.SystemPrompt[AgentLoopHost]? {
  @system_prompt.SystemPrompt::from_context(ctx, fn(service) {
    match service {
      Prompt(prompt) => Some(prompt)
      _ => None
    }
  })
}

///|
/// The `tools` handle a loop-test context holds.
fn host_tools_of(
  ctx : @cordis.Context[AgentLoopHost],
) -> @tools.ToolRuntime[AgentLoopHost] {
  let resolved = @tools.ToolRuntime::from_context(ctx, fn(service) {
    match service {
      Tools(runtime) => Some(runtime)
      _ => None
    }
  })
  match resolved {
    Some(runtime) => runtime
    None => abort("this context does not resolve a tools service")
  }
}

///|
/// Unwrap a call the test expects to succeed.
fn[T, E] loop_ok(result : Result[T, E]) -> T {
  match result {
    Ok(value) => value
    Err(_) => abort("unexpected rejection")
  }
}

///|
/// Build one loop over a fresh graph.
///
/// `persistence` mounts the optional seam under `sessionPersistence`, which is
/// what the config-driven branches read (`index.ts:430`, `:732`, `:860`).
/// `identities` pre-provisions the launcher-owned identity map under
/// `configuredAgentIdentities`, which the constructor reads at `:392`.
fn loop_harness(
  config? : @agent_loop.AgentLoopConfig,
  prompt_config? : @system_prompt.PromptConfig,
  persistence? : @agent_loop.SessionPersistence,
  identities? : @agent_loop.ConfiguredAgentIdentities,
  llm_seam? : @agent_loop.LlmSeam,
  warnings? : Array[String],
) -> LoopHarness raise {
  let ctx : @cordis.Context[AgentLoopHost] = @cordis.Context::new()
  let prompt = loop_ok(
    @system_prompt.SystemPrompt::new(ctx, config?=prompt_config),
  )
  let _ = loop_ok(prompt.register(fn(prompt) { Prompt(prompt) }))
  let runtime = loop_ok(@tools.ToolRuntime::new(ctx, host_prompt_of))
  let _ = loop_ok(runtime.register_service(fn(runtime) { Tools(runtime) }))
  let tools = host_tools_of(ctx)
  let sessions = @session.SessionStore::new()
  let projections = @session_projection.SessionProjectionRegistry::new(
    ctx, sessions,
  )
  // Admission reads the committed `systemSections` projection; every loop-level
  // assembly carries its Session, so the harness mounts it once.
  let _ = loop_ok(prompt.register_admission(projections))
  let agents = @agent.AgentRegistry::new(ctx)
  let llm = ScriptedLlm::new()
  let notes : Array[@agent.AgentNotification] = []
  let warnings : Array[String] = warnings.unwrap_or([])
  let _ = agents.on_notification(
    fn(_agent, notification) {
      notes.push(notification)
      Ok(())
    },
    ctx,
  )
  // Mount the optional seams before the loop reads them: the constructor
  // resolves `configuredAgentIdentities` (`:392`) and every lifecycle resolves
  // `sessionPersistence` (`:430`).
  match identities {
    Some(map) => {
      let _ = ctx.provide(
        @agent_loop.configured_agent_identities_key,
        Identities(map),
      )
      ()
    }
    None => ()
  }
  match persistence {
    Some(backend) => {
      let _ = ctx.provide(
        @agent_loop.session_persistence_service,
        Persist(backend),
      )
      ()
    }
    None => ()
  }
  let deps : @agent_loop.AgentLoopDeps[AgentLoopHost] = {
    llm: llm_seam.unwrap_or(llm.seam()),
    agents,
    system_prompt: prompt,
    projections,
    store: sessions,
    tools,
    persistence: fn(service) {
      match service {
        Persist(backend) => Some(backend)
        _ => None
      }
    },
    identities: fn(service) {
      match service {
        Identities(map) => Some(map)
        _ => None
      }
    },
  }
  let created = match config {
    Some(config) => @agent_loop.AgentLoop::new(ctx, deps, config~)
    None => @agent_loop.AgentLoop::new(ctx, deps)
  }
  let _ = loop_ok(created.provide(fn(service) { Loop(service) }))
  created.set_warning_sink(fn(message) { warnings.push(message) })
  {
    ctx,
    llm,
    service: created,
    agents,
    sessions,
    projections,
    tools,
    notes,
    warnings,
  }
}

///|
/// Mount a persistence backend on a live harness — *after* the loop
/// constructed.
///
/// This is `shutdown-drain.spec.ts:51`'s `describe.each(['backend-first', 'loop-first'])` and the `it` at `:52`: the `loop-first` ordering, and it works
/// because every read of the service is a call-site lookup
/// (`loop.mbt:AgentLoop::persistence`) rather than a value captured by the
/// constructor.
fn LoopHarness::mount_persistence(
  harness : LoopHarness,
  backend : @agent_loop.SessionPersistence,
) -> Unit {
  let _ = harness.ctx.provide(
    @agent_loop.session_persistence_service,
    Persist(backend),
  )
}

///|
/// The loop handle a context holds under `agentLoop`.
fn loop_of(
  ctx : @cordis.Context[AgentLoopHost],
) -> @agent_loop.AgentLoop[AgentLoopHost] {
  let resolved = @agent_loop.AgentLoop::from_context(ctx, fn(service) {
    match service {
      Loop(service) => Some(service)
      _ => None
    }
  })
  match resolved {
    Some(service) => service
    None => abort("this context does not resolve an agentLoop service")
  }
}

///|
/// Create one agent through the loop's own `create` (`index.ts:704`).
fn loop_create(
  harness : LoopHarness,
  id : String,
  options? : @agent.AgentOptions,
  meta? : @session.SessionMetaOptions,
) -> @agent.Agent[AgentLoopHost] raise {
  harness.service.create(@session.session_id(id), options?, meta?)
}

///|
/// Create one agent through the registry's factory path
/// (`AgentRegistry::create` → `AgentLoop::create_agent`).
fn loop_create_via_factory(
  harness : LoopHarness,
  id : String,
) -> @agent.AgentHandle[AgentLoopHost] raise {
  harness.agents.create(@agent.CreateAgentOptions::of(@session.session_id(id)))
}

///|
/// Queue one prompt and drain the driver inside the initiator boundary the tool
/// scheduler resolves through.
fn loop_followup(
  harness : LoopHarness,
  agent : @agent.Agent[AgentLoopHost],
  text : String,
) -> Unit raise {
  harness.agents.with_initiator(agent, fn() raise {
    (agent.driver().followup)(user_message(text))
  })
}

///|
/// The `tools` array of the newest logged request header, by tool name.
fn header_tool_names(session : @session.Session) -> Array[String]? {
  match @session.fold_request_header(session.snapshot_events()) {
    Some(header) =>
      match header.tools {
        Some(tools) => Some(tools.map(fn(tool) { tool.name }))
        None => Some([])
      }
    None => None
  }
}

///|
/// Register one content tool the loop's agents will advertise.
fn loop_register_tool(harness : LoopHarness, name : String) -> Unit raise {
  let definition = content_tool(name, true, fn(_arguments) {
    [@llm.Text({ text: name, })]
  })
  let _ = loop_ok(harness.tools.register(definition))
}
