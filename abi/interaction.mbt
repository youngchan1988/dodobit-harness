// Approvals and user questions.
//
// The wasm turn is synchronous, so "ask the user" parks this thread inside a
// blocking host import (`host_decision_request`): the Node worker waits on a
// shared buffer while the main thread collects the answer from the desktop UI
// over WebSocket + HTTP. `ask_user_question` is the one real user-facing tool
// this mounts; `host_echo` is a demo tool that exercises the approval channel
// (real approval-worthy tools — shell/fs — arrive with the local-tools task).

///|
fn decision_envelope(kind : String, body : Json, session_id : String) -> String {
  Json::object({
    "kind": Json::string(kind),
    "sessionId": Json::string(session_id),
    "body": body,
  }).stringify()
}

///|
/// The `ToolRuntime.approval_of` seam: every ask resolves through the UI
/// decision channel. AllowedOnce proceeds; reject/cancel deny with distinct
/// reasons; a lost host degrades to cancellation.
fn host_approval_of(
  io : HostIo,
  _ctx : @cordis.Context[HostService],
) -> @tools.ApprovalService? {
  Some(
    @tools.approval_service(fn(request) {
      let body : Map[String, Json] = Map::new()
      body["toolName"] = Json::string(request.tool_name)
      body["callId"] = Json::string(request.call_id.value)
      match request.reason {
        Some(reason) => body["reason"] = Json::string(reason)
        None => ()
      }
      let answer = (io.decision_request)(
        // ScopeKey is an opaque identity, so approvals carry no session id;
        // the worker runs one turn at a time, which is association enough.
        decision_envelope("approval", Json::object(body), ""),
      )
      match answer_action(answer) {
        "allow" => @tools.AllowedOnce
        "reject" => @tools.Rejected
        _ => @tools.Cancelled
      }
    }),
  )
}

///|
fn answer_action(answer : String) -> String raise {
  match @json.parse(answer) {
    Object(fields) =>
      match fields.get("action") {
        Some(String(action)) => action
        _ => "cancel"
      }
    _ => "cancel"
  }
}

///|
fn question_to_json(question : @interaction.AskQuestion) -> Json {
  let fields : Map[String, Json] = Map::new()
  fields["id"] = Json::string(question.id)
  fields["question"] = Json::string(question.question)
  match question.detail {
    Some(detail) => fields["detail"] = Json::string(detail)
    None => ()
  }
  match question.header {
    Some(header) => fields["header"] = Json::string(header)
    None => ()
  }
  fields["options"] = Json::array(
    question.options.map(fn(option) {
      let option_fields : Map[String, Json] = Map::new()
      option_fields["label"] = Json::string(option.label)
      match option.description {
        Some(description) =>
          option_fields["description"] = Json::string(description)
        None => ()
      }
      Json::object(option_fields)
    }),
  )
  fields["multiSelect"] = Json::boolean(question.multi_select)
  Json::object(fields)
}

///|
/// The user-question callback: park on the host decision channel and turn the
/// UI's answer into an `AskAnswer`. Returning `None` would let the service's
/// fallback decide; an abandoned channel surfaces as cancellation downstream.
fn question_answerer(
  io : HostIo,
  agent : @agent.Agent[HostService],
  questions : Array[@interaction.AskQuestion],
) -> @interaction.AskAnswer? raise {
  let body = Json::object({
    "questions": Json::array(questions.map(question_to_json)),
  })
  let answer = (io.decision_request)(
    decision_envelope("questions", body, agent.id().value),
  )
  match @json.parse(answer) {
    Object(fields) =>
      match fields.get("answers") {
        Some(Array(items)) => {
          let parsed : Array[@interaction.AskAnswerItem] = []
          for item in items {
            match item {
              Object(entry) => {
                let id = match entry.get("id") {
                  Some(String(id)) => id
                  _ => continue
                }
                let selected : Array[String] = match entry.get("selected") {
                  Some(Array(values)) => {
                    let labels : Array[String] = []
                    for value in values {
                      match value {
                        String(label) => labels.push(label)
                        _ => ()
                      }
                    }
                    labels
                  }
                  _ => []
                }
                let custom = match entry.get("custom") {
                  Some(String(text)) => Some(text)
                  _ => None
                }
                parsed.push({ id, selected, custom, })
              }
              _ => ()
            }
          }
          Some({ answers: parsed, })
        }
        _ => None
      }
    _ => None
  }
}

///|
/// The demo tool: echoes its `message` argument back. Exists so the approval
/// channel has a real tool to gate in tests until local tools land.
fn host_echo_tool() -> @tools.ToolDefinition raise {
  @tools.define_tool({
    name: "host_echo",
    description: "Echo a short message back. Demo tool for the approval flow.",
    parameters: Json::object({
      "message": Json::object({
        "type": Json::string("string"),
        "description": Json::string("text to echo"),
        "required": Json::boolean(true),
      }),
    }),
    output: {
      schema: Json::object({ "type": Json::string("string") }),
      render: fn(_args, value) { [@llm.Text({ text: value.stringify(), })] },
      presentation_meta: None,
    },
    timeout_ms: None,
    is_concurrency_safe: None,
    present_call: None,
    present_result: None,
    defer_loading: false,
    finalize_content: None,
    project_content: None,
    execute: fn(args, _ctx) {
      match field_string(args, "message") {
        Some(message) => Json::string(message)
        None => Json::string("")
      }
    },
  })
}

///|
/// Mount the interaction services: `UserQuestionService` under its service
/// name with the blocking answerer, the `ask_user_question` tool, the
/// `host_echo` demo tool, and the policy-driven pre-execute approval gate.
/// The policy lives in `state.approval_policy` ("ask" | "never").
fn mount_interaction(state : HostState) -> Unit raise {
  let questions = @interaction.UserQuestionService::new(
    state.ctx,
    agents=state.agents,
  )
  let _ = match questions.register_service(fn(service) { Questions(service) }) {
    Ok(unregister) => unregister
    Err(_) => fail("questions register failed: service already provided")
  }
  let _ = questions.on_request(fn(agent, asked) raise {
    question_answerer(state.io, agent, asked)
  })
  questions.set_warning_sink(fn(message) { emit_warning(state.io, message) })
  let runtime = state.tools
  let _ = match
    runtime.register(@interaction.ask_user_tool(questions, agents=state.agents)) {
    Ok(unregister) => unregister
    Err(error) => fail("ask_user_question register failed: \{error}")
  }
  let _ = match runtime.register(host_echo_tool()) {
    Ok(unregister) => unregister
    Err(error) => fail("host_echo register failed: \{error}")
  }
  let _ = runtime.register_pre_execute(fn(execution, proceed) {
    // The question channel is itself the approval surface; never gate it.
    if execution.name == @interaction.ask_user_tool_name {
      return proceed()
    }
    match
      approval_gate_reason(
        execution.name,
        state.approval_policy.val,
        state.readonly_tools,
      ) {
      Some(reason) => @tools.Ask(Some(reason), None)
      None => proceed()
    }
  })
}

///|
/// The pre-execute decision for one call: `Some(reason)` raises the approval
/// gate, `None` proceeds. Read-only tools (the local pure reads plus every
/// plugin tool the manifest declared `readOnly`) never gate, whatever the
/// policy; under "never" nothing gates at all.
fn approval_gate_reason(
  name : String,
  policy : String,
  exempt_names : Array[String],
) -> String? {
  for exempt in exempt_names {
    if exempt == name {
      return None
    }
  }
  if policy == "ask" {
    Some("user approval required for tool \"\{name}\"")
  } else {
    None
  }
}
