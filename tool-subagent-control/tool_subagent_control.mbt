// The `list_agents` control tool: a thin model-facing adapter over the
// subagent catalog tree and the live agent registry.
//
// Ported from deepseek-harness
// `packages/subagent/tool-subagent-control/src/list-agents.ts` (145 lines):
// the registration at `:37-145`, the tree walk in
// `subagent/src/list-children.ts:73-143`, the name addressing from
// `subagent/src/names.ts`, and the presentation rules at `:20-56` — the root
// row is `lead`, a descendant's name is its path from the root, one-shot and
// external children are omitted, and status reads the live agent registry.
// Names arrived in 0.2.2-alpha.2 (`ff563d07e0`, `a4c933ad1f`); the tree-wide
// presentation and the fan-out diagnostics arrived with them.
//
// # Deviations from the TS source, all deliberate
//
// **Capacity is not presented.** TS reports `running`/`limit` from the
// activation manager (`ctx.subagents.capacityOf`), whose shared limit and
// occupied slots are manager state. The port has no activation capacity
// (`ACTIVATION_LIMIT_REACHED` has no producer), so the output carries only the
// `agents` array.
//
// **Every row keeps its durable id.** TS addresses members by name because
// `send_message` resolves names; the port has no name resolution or messaging
// surface, so hiding the id would leave the model unable to correlate a row
// with the `child_id` its delegation returned.
//
// **`send_message`, `interrupt_agent`, and `wait_agent` are not ported** —
// they are the async manager's continuation and wait surface.
//
// **`corrupt` has no producer.** TS distinguishes a session-query corruption
// from an unavailable branch; the port reads live Sessions directly, so an
// unreadable branch is always `unavailable`, while `unknown` children stay
// `unsupported`.

///|
/// The tool name. Source: `list-agents.ts:39`.
pub let tool_name : String = "list_agents"

///|
/// The tool description. Source: `list-agents.ts:42-54`, with the messaging
/// and capacity sentences dropped because neither surface is ported.
pub let tool_description : String = "List your entire subagent tree: the root agent and all reachable continuable descendants, including yourself. Rows carry names, descriptions, and status. A descendant's name is its path from the root, such as reviewer/checker. running means it is working; inactive means no turn is executing; it does not indicate task completion, success, or failure. corrupt, unsupported, or unavailable means this row's own descendants could not be read; the row itself is still a member of your tree. While you remain active, you will be notified when a direct child finishes; there is no need to keep checking its status."

///|
/// Build the `list_agents` tool over one runtime.
/// Source: `list-agents.ts:37-145`.
pub fn[V] list_agents_tool(
  runtime : @subagent.SubagentRuntime[V],
  agents~ : @agent.AgentRegistry[V],
) -> @tools.ToolDefinition raise Error {
  @tools.define_tool({
    name: tool_name,
    description: tool_description,
    parameters: Json::object({}),
    // Catalog observations are read-only and release their Session handles.
    is_concurrency_safe: Some(fn(_arguments) { true }),
    output: {
      schema: Json::object({
        "type": Json::string("array"),
        "items": Json::object({
          "type": Json::string("object"),
          "additionalProperties": Json::boolean(false),
          "properties": Json::object({
            "name": Json::object({
              "type": Json::string("string"),
              "required": Json::boolean(true),
            }),
            "id": Json::object({
              "type": Json::string("string"),
              "required": Json::boolean(true),
            }),
            "status": Json::object({
              "type": Json::string("string"),
              "required": Json::boolean(true),
              "enum": Json::array([
                Json::string("running"),
                Json::string("inactive"),
                Json::string("corrupt"),
                Json::string("unsupported"),
                Json::string("unavailable"),
              ]),
            }),
            "description": Json::object({ "type": Json::string("string") }),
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
                    let name = match fields.get("name") {
                      Some(String(name)) => name
                      _ => ""
                    }
                    let status = match fields.get("status") {
                      Some(String(status)) => status
                      _ => ""
                    }
                    let description = match fields.get("description") {
                      Some(String(description)) => " — " + description
                      _ => ""
                    }
                    name + " [" + status + "]" + description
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
      let root = runtime.root_of(agent)
      let rows = match runtime.list_descendants(root.session()) {
        Ok(rows) => rows
        Err(reason) => raise Failure(reason)
      }
      let entries : Array[Json] = [
        entry_json(
          "lead",
          root.id().value,
          status_of(agents, root.id()),
          Some("root agent"),
        ),
      ]
      for row in rows {
        match row {
          @subagent.Child(entry, _parent_id, _depth, path) =>
            project_child(agents, entries, entry, path)
          @subagent.Diagnostic(id, _parent_id, _depth, path, reason) =>
            entries.push(
              entry_json(path.unwrap_or(id.value), id.value, reason, None),
            )
        }
      }
      Json::array(entries)
    },
  })
}

///|
/// Project one readable child row: one-shot and external children cannot be
/// continued, so the model never selects them.
/// Source: `list-agents.ts:30-38` `project`.
fn[V] project_child(
  agents : @agent.AgentRegistry[V],
  entries : Array[Json],
  entry : @subagent.SubagentCatalogEntry,
  path : String?,
) -> Unit {
  if entry.mode != "continuable" {
    return
  }
  entries.push(
    entry_json(
      path.unwrap_or(entry.id.value),
      entry.id.value,
      status_of(agents, entry.id),
      entry.label,
    ),
  )
}

///|
/// One model-facing tree row.
fn entry_json(
  name : String,
  id : String,
  status : String,
  description : String?,
) -> Json {
  let fields : Map[String, Json] = Map([])
  fields["name"] = Json::string(name)
  fields["id"] = Json::string(id)
  fields["status"] = Json::string(status)
  match description {
    Some(description) => fields["description"] = Json::string(description)
    None => ()
  }
  Json::object(fields)
}

///|
/// Report turn activity without exposing whether the child is loaded.
/// Source: `list-agents.ts:24-26` `statusOf`.
fn[V] status_of(
  agents : @agent.AgentRegistry[V],
  id : @session.SessionId,
) -> String {
  match agents.get(id) {
    Some(live) =>
      match live.status() {
        @agent.Running => "running"
        _ => "inactive"
      }
    None => "inactive"
  }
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
