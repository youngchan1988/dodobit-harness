// Loop-level tool-order determinism.
//
// Ported from deepseek-harness
// `packages/core/agent-loop/tests/tool-order.spec.ts` (112 lines), all four
// cases.
//
// **This file is stage 11's hand-off.** `agent_test.mbt`'s header records the
// transfer: every case in the spec builds `ctx.plugin(AgentLoop, …)`, creates
// its agent through `ctx.agentLoop.create(...)`, and reads the logged
// `request/header` back through `foldRequestHeader(agent.session.snapshotEvents())`
// — so none of them could be carried by the component stage, and the stage-12
// brief added them to this stage's出处 list with "本阶段必须承接，不得再次漏项".
//
// The canonicalisation itself lives in `system-prompt` (`orders.mbt`, ported in
// stage 4); what these four cases uniquely assert is that the *loop* logs and
// dispatches the canonicalised order rather than the registration order, and
// that a `toolOrder` naming an unregistered tool closes a no-step turn.

///|
/// The tool names one dispatched request carried, or `[]`.
fn dispatched_tool_names(harness : LoopHarness, index : Int) -> Array[String] {
  let seen = harness.llm.seen()
  if index >= seen.length() {
    []
  } else {
    seen[index].tool_names
  }
}

///|
/// Source: `tool-order.spec.ts:70` — the header and the dispatched request both
/// carry the canonical (lexicographic) order, not the registration order.
test "logs the request/header with tools in canonical order, not registration order (tool-order.spec.ts:70)" {
  let harness = loop_harness()
  loop_register_tool(harness, "zulu")
  loop_register_tool(harness, "alpha")
  loop_register_tool(harness, "mike")
  let agent = loop_create(harness, "order", options=mock_options())
  harness.llm.push(text_response("done"))
  loop_followup(harness, agent, "go")
  assert_eq(header_tool_names(agent.session()), Some(["alpha", "mike", "zulu"]))
  assert_eq(dispatched_tool_names(harness, 0), ["alpha", "mike", "zulu"])
}

///|
/// Source: `tool-order.spec.ts:82` — the assembly canonicalises, so two
/// different registration orders produce the same header.
test "produces the same header order for any registration order (tool-order.spec.ts:82)" {
  let ascending = loop_harness()
  loop_register_tool(ascending, "alpha")
  loop_register_tool(ascending, "mike")
  loop_register_tool(ascending, "zulu")
  let first = loop_create(ascending, "ascending", options=mock_options())
  ascending.llm.push(text_response("done"))
  loop_followup(ascending, first, "go")
  let descending = loop_harness()
  loop_register_tool(descending, "zulu")
  loop_register_tool(descending, "mike")
  loop_register_tool(descending, "alpha")
  let second = loop_create(descending, "descending", options=mock_options())
  descending.llm.push(text_response("done"))
  loop_followup(descending, second, "go")
  assert_eq(
    header_tool_names(second.session()),
    Some(["alpha", "mike", "zulu"]),
  )
  assert_eq(
    header_tool_names(second.session()),
    header_tool_names(first.session()),
  )
}

///|
/// Source: `tool-order.spec.ts:90` — a configured `toolOrder` decides the
/// header and the dispatched request alike.
test "honors a configured toolOrder in the logged header and the dispatched request (tool-order.spec.ts:90)" {
  let harness = loop_harness(prompt_config={
    ..@system_prompt.PromptConfig::new(),
    tool_order: Some(["zulu", @system_prompt.tool_order_rest]),
  })
  loop_register_tool(harness, "alpha")
  loop_register_tool(harness, "zulu")
  loop_register_tool(harness, "mike")
  let agent = loop_create(harness, "configured-order", options=mock_options())
  harness.llm.push(text_response("done"))
  loop_followup(harness, agent, "go")
  assert_eq(header_tool_names(agent.session()), Some(["zulu", "alpha", "mike"]))
  assert_eq(dispatched_tool_names(harness, 0), ["zulu", "alpha", "mike"])
}

///|
/// Source: `tool-order.spec.ts:98` — a `toolOrder` naming a tool that is not
/// registered fails the assembly, and the turn closes without a step.
test "closes a no-step turn when toolOrder names an unregistered tool (tool-order.spec.ts:98)" {
  let harness = loop_harness(prompt_config={
    ..@system_prompt.PromptConfig::new(),
    tool_order: Some(["ghost", @system_prompt.tool_order_rest]),
  })
  loop_register_tool(harness, "alpha")
  let agent = loop_create(harness, "ghost-order", options=mock_options())
  harness.llm.push(text_response("never sent"))
  loop_followup(harness, agent, "go")
  assert_eq(harness.llm.seen().length(), 0)
  assert_eq(header_tool_names(agent.session()), None)
  let types = event_types(agent.session())
  assert_true(types.contains("turn/start"))
  assert_true(types.contains("turn/end"))
  assert_false(types.contains("step/start"))
  assert_false(types.contains("step/end"))
}
