// The loop's tool-update admission: developer messages, header binding, and
// the tool history carried to the runtime.
//
// Ported from deepseek-harness `packages/core/agent-loop/tests/tool-updates.spec.ts`
// (141 lines). The spec observes the *adapter-visible* request, which upstream
// has already projected through `projectToolUpdates` by then (`llm/index.ts:1107`);
// the port's `LlmSeam` is the runtime boundary itself, so these cases assert the
// same facts one step earlier — on the committed log and on `LoopRequest` — and
// leave the projection to the host. That is why a former
// `expect(developerContent(request)).toEqual([])` becomes "the loop DID carry
// the developer message, and its block content is the one logged".

///|
/// Register a tool and return its disposal handle, which the cases use to
/// remove it from the live registry.
fn loop_register_tool_handle(
  harness : LoopHarness,
  name : String,
) -> @cordis.Disposable raise {
  let definition = content_tool(name, true, fn(_arguments) {
    [@llm.Text({ text: name, })]
  })
  loop_ok(harness.tools.register(definition))
}

///|
/// Every committed `developer/message` event, in log order.
fn developer_events(session : @session.Session) -> Array[@session.SessionEvent] {
  let events : Array[@session.SessionEvent] = []
  for event in session.snapshot_events() {
    match event.data {
      @session.DeveloperMessage(_) => events.push(event)
      _ => ()
    }
  }
  events
}

///|
/// Every committed `request/header` event, in log order.
fn header_events(session : @session.Session) -> Array[@session.SessionEvent] {
  let events : Array[@session.SessionEvent] = []
  for event in session.snapshot_events() {
    match event.data {
      @session.RequestHeader(_) => events.push(event)
      _ => ()
    }
  }
  events
}

///|
/// The tool-change blocks of one message, as `+name` / `-name`, in block
/// order.
fn tool_change_names_of(blocks : Array[@llm.ContentBlock]) -> Array[String] {
  let names : Array[String] = []
  for block in blocks {
    match block {
      @llm.ToolAddition(name) => names.push("+" + name)
      @llm.ToolRemoval(name) => names.push("-" + name)
      _ => ()
    }
  }
  names
}

///|
/// The tool names one committed tool-change message names, in block order.
fn tool_change_names(message : @llm.Message) -> Array[String] {
  tool_change_names_of(message.content)
}

///|
/// A loop harness whose seam declares one tool-update mode for every route and
/// answers with the given script. The scripted seam records the same requests
/// `ScriptedLlm` records, so the cases read them through its `seen()`.
fn loop_harness_with_tool_update(
  tool_update : @llm.ToolUpdate,
) -> (LoopHarness, ScriptedLlm) raise {
  let scripted = ScriptedLlm::new()
  let base = scripted.seam()
  let seam : @agent_loop.LlmSeam = {
    prepare_call: fn(config, _signal, _configure) {
      Ok(
        Some({
          config,
          adapter_defaults: { reasoning_effort: false, max_tokens: false, },
          system_prompt_update: None,
          context_window: None,
          tool_update: Some(tool_update),
          stream: base.stream,
        }),
      )
    },
    stream: base.stream,
  }
  (loop_harness(llm_seam=seam), scripted)
}

///|
/// Source: `tool-updates.spec.ts:50` — "logs additions bound to the new header
/// and removals without one, after the first header". The first header is never
/// a change, an addition cites the header that declares it, a removal cites
/// none, and the runtime sees the growing history.
test "logs additions bound to the new header and removals without one, after the first header (tool-updates.spec.ts:50)" {
  let harness = loop_harness()
  let agent = loop_create(harness, "tool-updates", options=mock_options())
  let dispose_search = loop_register_tool_handle(harness, "search")
  for _ in 0..<4 {
    harness.llm.push(text_response("ok"))
  }
  loop_followup(harness, agent, "first")
  let session = agent.session()
  assert_eq(developer_events(session).length(), 0)

  let _ = loop_register_tool_handle(harness, "fetch")
  loop_followup(harness, agent, "second")
  let additions = developer_events(session)
  assert_eq(additions.length(), 1)
  let addition = additions[0]
  match addition.data {
    @session.DeveloperMessage(data) => {
      assert_eq(data.turn, 2)
      assert_eq(data.step, 1)
      // The addition is bound to the header this attempt logged, which is the
      // second header overall.
      let headers = header_events(session)
      assert_eq(headers.length(), 2)
      assert_eq(data.header_seq, Some(headers[1].seq))
      assert_eq(data.message.role, @llm.Developer)
      assert_eq(
        data.message.source,
        @llm.Named("tool-registry", @llm.Undeclared),
      )
      assert_eq(tool_change_names(data.message), ["+fetch"])
    }
    _ => abort("expected a developer/message event")
  }
  assert_eq(addition.surface_op, Some(@session.Append))

  dispose_search()
  loop_followup(harness, agent, "third")
  let with_removal = developer_events(session)
  assert_eq(with_removal.length(), 2)
  match with_removal[1].data {
    @session.DeveloperMessage(data) => {
      // A removal names only session-local tools, so it must not carry a
      // header binding.
      assert_eq(data.header_seq, None)
      assert_eq(tool_change_names(data.message), ["-search"])
    }
    _ => abort("expected a developer/message event")
  }

  loop_followup(harness, agent, "fourth")
  assert_eq(developer_events(session).length(), 2)
  let seen = harness.llm.seen()
  assert_eq(seen.length(), 4)
  // The runtime is handed the active declarations plus one update per
  // recorded developer message; the fourth request adds no new one.
  assert_eq(seen.map(fn(request) { request.tool_history_updates }), [0, 1, 2, 2])
  assert_eq(seen[3].tool_history_tools, ["search"])
  assert_eq(
    seen[3].tool_history_updates,
    session.tool_history().updates.length(),
  )
  // The loop carries the developer message; projection into the adapter's
  // view is the host's job (`projectToolUpdates`), one layer below this seam.
  assert_eq(seen[1].developer_blocks.length(), 1)
  assert_eq(tool_change_names_of(seen[1].developer_blocks[0]), ["+fetch"])
  assert_eq(seen[2].developer_blocks.length(), 2)
  // The machine-facing header names only the live declarations; the removed
  // tool is gone from it while its removal stays in the tool history.
  match header_tool_names(session) {
    Some(names) => assert_eq(names, ["fetch"])
    None => abort("expected a logged request header")
  }
}

///|
/// Source: `tool-updates.spec.ts:87` — "sends deferred declarations and
/// recorded update blocks on an in-history route". A route that declares tool
/// updates records every change as an in-history developer message instead of
/// starting a new prompt series.
test "sends deferred declarations and recorded update blocks on an in-history route (tool-updates.spec.ts:87)" {
  let (harness, scripted) = loop_harness_with_tool_update(@llm.InHistory)
  let _ = loop_register_tool_handle(harness, "search")
  for _ in 0..<3 {
    scripted.push(text_response("ok"))
  }
  let agent = loop_create(harness, "in-history", options=mock_options())
  loop_followup(harness, agent, "first")
  let dispose_fetch = loop_register_tool_handle(harness, "fetch")
  loop_followup(harness, agent, "second")
  dispose_fetch()
  loop_followup(harness, agent, "third")
  let session = agent.session()

  let reasons : Array[(@session.RequestHeaderReason, Bool)] = []
  for event in header_events(session) {
    match event.data {
      @session.RequestHeader(data) =>
        reasons.push((data.reason, data.starts_series))
      _ => ()
    }
  }
  assert_eq(reasons, [
    (@session.Initial, false),
    (@session.Change, false),
    (@session.Change, false),
  ])

  let seen = scripted.seen()
  assert_eq(seen.length(), 3)
  assert_eq(seen[0].tool_names.length(), 1)
  assert_true(seen[0].tool_names.contains("search"))
  assert_true(seen[1].tool_names.contains("search"))
  assert_true(seen[1].tool_names.contains("fetch"))
  // The loop hands the runtime the live declarations; the runtime's own
  // `projectToolUpdates` re-expands them from `tool_history` so an in-history
  // route keeps the additions it already declared — which is why request three
  // carries two updates rather than a fresh declaration list.
  assert_eq(seen[2].tool_names, ["search"])
  assert_eq(seen[1].tool_history_updates, 1)
  assert_eq(seen[2].tool_history_updates, 2)
  assert_eq(seen[1].developer_blocks.length(), 1)
  assert_eq(seen[2].developer_blocks.length(), 2)
  // The active declaration series is never restarted: search opened it.
  assert_eq(seen[2].tool_history_tools, ["search"])
  match header_tool_names(session) {
    Some(names) => {
      assert_eq(names.length(), 1)
      assert_true(names.contains("search"))
    }
    None => abort("expected a logged request header")
  }
}

// ---------------------------------------------------------------------------
// Step-time tool activation (`tool-updates.spec.ts:120-260`, rc.3 `9d0c97b9d2`)
//
// The suite's `describe('step-time tool activation')` pins the agent-loop half
// of conditional admission: the step's captured selection drives `when`, the
// resolved set decides declarations and dispatch, and a raised condition ends
// the turn with `TOOL_ACTIVATION_FAILED`. Two of its cases have no subject in
// the synchronous port and are recorded here rather than dropped silently: the
// async-condition cancellation case (`:162`) needs a condition that can still
// be in flight, and "closes the step tool set after a rejected proposal"
// (`:225`) reads `context.toolSet.view(agent)` inside a prompt section, which
// the port cannot expose because `AssembleContext` carries the already-filtered
// provider result instead of the set (`system-prompt/types.mbt`). The set's
// closure is structural here: it is private to the step and disposed at every
// exit of `pre_step` / `drive_turn`.
// ---------------------------------------------------------------------------

///|
/// `tool-updates.spec.ts:122`: the condition sees the step's captured model
/// selection, so a tool enabled for one model is neither declared nor callable
/// under another. The historical name then answers `UNKNOWN_TOOL`.
test "uses the step model selection for conditions and rejects a historical name after removal (tool-updates.spec.ts:122)" {
  let harness = loop_harness()
  let agent = loop_create(harness, "activation-model", options=mock_options())
  let selected : Array[String] = []
  let calls : Ref[Int] = { val: 0, }
  let definition = content_tool("conditional", true, fn(_arguments) {
    calls.val = calls.val + 1
    [@llm.Text({ text: "done", })]
  })
  let _ = loop_ok(
    harness.tools.register(
      definition,
      options=@tools.ToolRegistrationOptions::new(when=fn(context) {
        selected.push(context.model_selection.model)
        context.model_selection.model == "enabled"
      }),
    ),
  )
  let select = fn(model : String) {
    agent.model().select({ provider: "mock", model, reasoning_effort: None, }) catch {
      _ => abort("the live agent must accept a model selection")
    }
  }
  select("enabled")
  harness.llm.push(tool_response("allowed", "conditional", "{}"))
  harness.llm.push(text_response("done"))
  loop_followup(harness, agent, "enabled")
  select("disabled")
  harness.llm.push(tool_response("removed", "conditional", "{}"))
  harness.llm.push(text_response("done"))
  loop_followup(harness, agent, "try the historical name")

  // One step resolution per step: the tool-call step and the text step of each
  // turn, each carrying that step's captured selection.
  assert_eq(selected, ["enabled", "enabled", "disabled", "disabled"])
  assert_eq(calls.val, 1)
  assert_eq(harness.llm.seen().map(fn(request) { request.model }), selected)
  // The withheld tool left the declaration set, which logs a removal.
  let developers = developer_events(agent.session())
  match developers[developers.length() - 1].data {
    @session.DeveloperMessage(data) =>
      assert_eq(tool_change_names(data.message), ["-conditional"])
    _ => abort("the last developer event must be the tool-change message")
  }
  let mut result_code : String? = None
  for event in agent.session().snapshot_events() {
    match event.data {
      @session.ToolResult(data) =>
        if result_call_id(data) == "removed" {
          result_code = match data.error {
            Some(error) => Some(error.code)
            None => None
          }
        }
      _ => ()
    }
  }
  assert_eq(result_code, Some("UNKNOWN_TOOL"))
}

///|
/// `tool-updates.spec.ts:204`: a raised condition fails step preparation
/// instead of removing the tool. Nothing about the step is admitted — no
/// request reaches the runtime — and the turn ends with the activation code.
test "reports condition failures without admitting a partial request (tool-updates.spec.ts:204)" {
  let harness = loop_harness()
  let agent = loop_create(harness, "activation-failure", options=mock_options())
  let definition = content_tool("conditional", true, fn(_arguments) {
    [@llm.Text({ text: "unused", })]
  })
  let _ = loop_ok(
    harness.tools.register(
      definition,
      options=@tools.ToolRegistrationOptions::new(when=fn(_context) raise {
        raise Failure("credential storage unavailable")
      }),
    ),
  )
  loop_followup(harness, agent, "inspect")

  assert_eq(harness.llm.seen().length(), 0)
  let types = event_types(agent.session())
  for forbidden in ["request/header", "system/message", "user/message"] {
    assert_false(types.contains(forbidden))
  }
  match turn_end_reason(agent.session()) {
    Some(@session.Error(failure)) =>
      assert_eq(failure.code, "TOOL_ACTIVATION_FAILED")
    _ => abort("the turn must end with the activation failure")
  }
}
