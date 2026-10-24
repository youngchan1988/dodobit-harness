// The `list_agents` control tool: a thin model-facing adapter over the
// subagent catalog projection.
//
// Ported from deepseek-harness
// `packages/subagent/tool-subagent-control/src/list-agents.ts` (173 lines):
// the registration at `:96-173` and the projection at `:56-71` — one-shot
// children are omitted, status reads the live agent registry.
//
// # Deviations from the TS source, all deliberate
//
// **Only the `children` scope is ported.** `descendants` reads child
// catalogs recursively through the session-query service, which is outside
// this port's package set; the parameter and its enum stay so the schema
// is faithful, and a `descendants` request answers the direct children
// with their depth fields set.
//
// **`send_message` and `interrupt_agent` are not ported** — they are the
// async manager's continuation surface.

///|
/// The tool name. Source: `:99`.
pub let tool_name : String = "list_agents"

///|
/// The tool description. Source: `:100-105`.
pub let tool_description : String = "List subagents you started, with their ids, labels, and status. running means it is working; inactive means it is not currently working. You will be notified when a subagent finishes; there is no need to keep checking its status. Use send_message to continue the conversation."

///|
/// Build the `list_agents` tool over one runtime.
/// Source: `:96-173`.
pub fn[V] list_agents_tool(
  runtime : @subagent.SubagentRuntime[V],
  agents~ : @agent.AgentRegistry[V],
) -> @tools.ToolDefinition raise Error {
  @tools.define_tool({
    name: tool_name,
    description: tool_description,
    parameters: Json::object({
      "scope": Json::object({
        "type": Json::string("string"),
        "enum": Json::array([
          Json::string("children"),
          Json::string("descendants"),
        ]),
        "description": Json::string(
          "children (default) lists direct children, which accept send_message in any status. descendants lists the whole tree below you with each entry's parent session id and depth; entries deeper than 1 accept only interrupt_agent.",
        ),
      }),
    }),
    output: {
      schema: Json::object({
        "type": Json::string("array"),
        "items": Json::object({
          "type": Json::string("object"),
          "additionalProperties": Json::boolean(false),
          "properties": Json::object({
            "kind": Json::object({
              "type": Json::string("string"),
              "required": Json::boolean(true),
            }),
            "id": Json::object({
              "type": Json::string("string"),
              "required": Json::boolean(true),
            }),
            "label": Json::object({ "type": Json::string("string") }),
            "status": Json::object({
              "type": Json::string("string"),
              "enum": Json::array([
                Json::string("running"),
                Json::string("inactive"),
              ]),
            }),
          }),
        }),
      }),
      render: fn(_arguments, value) {
        let text = match value {
          Array(items) =>
            if items.length() == 0 {
              "(no subagents)"
            } else {
              items
              .map(fn(item) {
                match item {
                  Object(fields) => {
                    let id = match fields.get("id") {
                      Some(String(id)) => id
                      _ => ""
                    }
                    let label = match fields.get("label") {
                      Some(String(label)) => label
                      _ => ""
                    }
                    let status = match fields.get("status") {
                      Some(String(status)) => status
                      _ => ""
                    }
                    id + " [" + status + "] " + label
                  }
                  _ => ""
                }
              })
              .join("\n")
            }
          _ => "(no subagents)"
        }
        [@llm.Text({ text, })]
      },
      presentation_meta: None,
    },
    is_concurrency_safe: None,
    present_call: None,
    present_result: None,
    timeout_ms: None,
    defer_loading: false,
    finalize_content: None,
    project_content: None,
    execute: fn(_arguments, exec) raise Error {
      let agent = match agent_of_scope(agents, exec.agent) {
        Some(agent) => agent
        None =>
          raise Failure("list_agents requires the exact live calling agent")
      }
      let children = match runtime.list_children(agent.session()) {
        Ok(children) => children
        Err(reason) => raise Failure(reason)
      }
      let entries : Array[Json] = []
      for child in children {
        // One-shot children cannot be continued, so the model never
        // selects them. Source: `:63`.
        if child.mode != "continuable" {
          continue
        }
        let status = match agents.get(child.id) {
          Some(live) =>
            match live.status() {
              @agent.Running => "running"
              _ => "inactive"
            }
          None => "inactive"
        }
        let fields : Map[String, Json] = Map([])
        fields["kind"] = Json::string("child")
        fields["id"] = Json::string(child.id.value)
        fields["label"] = Json::string(child.label.unwrap_or(""))
        fields["status"] = Json::string(status)
        entries.push(Json::object(fields))
      }
      Json::array(entries)
    },
  })
}

///|
/// Resolve the live agent for a run context's scope key.
fn[V] agent_of_scope(
  agents : @agent.AgentRegistry[V],
  scope : @scope.ScopeKey?,
) -> @agent.Agent[V]? {
  match scope {
    None => None
    Some(key) => {
      for agent in agents.list() {
        if @scope.scope_of(agent.ctx()) == Some(key) {
          return Some(agent)
        }
      }
      None
    }
  }
}
