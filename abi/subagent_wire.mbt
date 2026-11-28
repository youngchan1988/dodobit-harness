// Subagents: one-shot child agents. The dsh form is asynchronous (the spawn
// tool returns a child id and a settlement message arrives later); under the
// synchronous wasm loop the equivalent one-shot shape is: create the child
// session (persisted, catalogued by its parent header), run its turn to
// completion right here, and return the child's final assistant text as the
// tool result. Concurrency is therefore 1 and the child blocks the parent
// turn — the documented sync-model deviation.
//
// The child rides the same pipeline as any session: loop.create (registry +
// driver + persistence + the store tap's event streaming), its own scope for
// approvals and skills, and the shared cancel flag. Depth is capped at one:
// children refuse to spawn grandchildren.

///|
/// Build and run one one-shot subagent, returning its final assistant text.
fn subagent_spawn(
  state : HostState,
  exec : @tools.ToolRunContext,
  prompt : String,
) -> String raise {
  let parent = match exec.agent {
    Some(scope) => local_agent_of_scope(state.agents, scope)
    None => None
  }
  let parent = match parent {
    Some(agent) => agent
    None => fail("subagents require the live calling agent")
  }
  let parent_id = parent.id().value
  // Depth guard: a child (delegation_depth >= 1) may not spawn.
  match parent.session().header.delegation_depth {
    Some(depth) if depth >= 1 =>
      fail(
        "subagent depth limit reached: run the task yourself instead of delegating again",
      )
    _ => ()
  }
  let number = state.next_number
  state.next_number = number + 1
  let child_id = "s\{number}"
  let options : @agent.AgentOptions = {
    ..@agent.AgentOptions::none(),
    provider: Some(state.provider),
    model: Some(state.model),
  }
  let meta : @session.SessionMetaOptions = {
    cwd: None,
    parent_session: Some(@session.session_id(parent_id)),
    created_at: None,
    is_seeded: None,
    origin: Some(@session.Subagent),
    delegation_depth: Some(1),
    agent_preset: None,
  }
  let child = state.agent_loop.create(
    @session.session_id(child_id),
    options~,
    meta~,
  )
  state.metas[child_id] = Json::object({
    "id": Json::string(child_id),
    "cwd": Json::string(""),
    "createdAt": Json::number((state.io.now_ms)().to_double()),
    "parentSession": Json::string(parent_id),
    "origin": Json::string("subagent"),
  })
  state.order.push(child_id)
  let message = @llm.create_user_message(
    id=@llm.message_id(host_next_message_id()),
    content=[@llm.Text({ text: prompt, })],
    source=@llm.User,
  )
  state.agents.with_initiator(child, fn() { (child.driver().followup)(message) })
  // The child's final assistant text is the delegation result.
  let events = child.session().snapshot_events()
  let parts : Array[String] = []
  for event in events {
    if event.event_type() == "assistant/message" {
      match event.data {
        @session.AssistantMessage(data) =>
          for block in data.message.content {
            match block {
              @llm.Text(payload) =>
                if payload.text != "" {
                  parts.push(payload.text)
                }
              _ => ()
            }
          }
        _ => ()
      }
    }
  }
  if parts.length() == 0 {
    return "(the subagent produced no text output)"
  }
  parts.join("\n")
}

///|
fn subagent_tool(state : HostState) -> @tools.ToolDefinition raise {
  @tools.define_tool({
    name: "subagent",
    description: "Delegate a self-contained subtask to a fresh subagent with its own session and tools; it runs to completion and its final answer comes back as the result.",
    parameters: Json::object({
      "description": Json::object({
        "type": Json::string("string"),
        "required": Json::boolean(true),
        "description": Json::string(
          "Short label for the delegation, 3-5 words (shown in the UI).",
        ),
      }),
      "prompt": Json::object({
        "type": Json::string("string"),
        "required": Json::boolean(true),
        "description": Json::string(
          "The complete, self-contained task for the subagent.",
        ),
      }),
    }),
    output: {
      schema: Json::object({ "type": Json::string("string") }),
      render: local_render_text,
      presentation_meta: None,
    },
    timeout_ms: None,
    is_concurrency_safe: None,
    present_call: None,
    present_result: None,
    defer_loading: false,
    finalize_content: None,
    project_content: None,
    execute: fn(args, exec) {
      let prompt = field_string(args, "prompt").unwrap_or("")
      if prompt == "" {
        raise Failure("invalid prompt: expected a non-empty string")
      }
      Json::string(subagent_spawn(state, exec, prompt))
    },
  })
}

///|
/// Register the subagent tool. Called once from host_build.
fn mount_subagent(state : HostState) -> Unit raise {
  let _ = match state.tools.register(subagent_tool(state)) {
    Ok(_) => ()
    Err(error) => fail("subagent register failed: \{error}")
  }
}
