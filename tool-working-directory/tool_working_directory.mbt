// The model-facing working-directory tool.
//
// Ported from deepseek-harness
// `packages/session/tool-working-directory/src/index.ts` (42 lines): the tool
// registration at `:20-41` — name, description, the single optional `cd`
// parameter, the `{ cwd }` output contract, and the handler that delegates
// everything to `WorkingDirectoryService`.
//
// # Deviations from the TS source, all deliberate
//
// **The tool is a value builder, not a cordis plugin.** TS ships `name` /
// `inject` / `apply` and registers into `ctx.tools` on load; the port's host
// calls `working_directory_tool` and registers the returned definition into
// its own `ToolRuntime` — the same host-owned wiring the tools package's own
// registrations use.
//
// **`exec.agent` is a scope key, and the tool resolves the agent through the
// registry.** The TS `ToolRunContext.agent` carries the live `Agent`; the
// port's run context carries the agent's scope key
// (`tools/types.mbt:150-151`), so the builder takes the `AgentRegistry` and
// finds the one live agent whose context carries that key. No match is the
// TS `exec.agent === undefined` error.
//
// **No signal.** The TS handler forwarded `exec.signal` to `ensure`/`set`;
// the port's `ToolRunContext` carries no signal (theme 2), so the calls run
// uncheckable-by-cancellation — the same degradation the tools execution
// pipeline's header documents for its own seam calls.

///|
/// The tool name. Source: `index.ts:23` `'working_directory'`.
pub let tool_name : String = "working_directory"

///|
/// The tool description. Source: `index.ts:25`.
pub let tool_description : String = "Read the current working directory, or change it with cd. Relative paths use the current directory. Existing shells and running processes keep their own directories."

///|
/// Find the live agent whose context carries one scope key.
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

///|
/// Read the `cd` argument off the validated tool input.
fn cd_argument(arguments : Json) -> String? {
  match arguments {
    Object(entries) =>
      match entries.get("cd") {
        Some(String(path)) => Some(path)
        _ => None
      }
    _ => None
  }
}

///|
/// Build the `working_directory` tool over one working-directory service.
/// All validation, persistence, recovery, and notification are the
/// service's; the tool itself is stateless.
/// Source: `index.ts:20-41` `apply`.
pub fn[V] working_directory_tool(
  service : @working_directory.WorkingDirectoryService[V],
  agents~ : @agent.AgentRegistry[V],
) -> @tools.ToolDefinition raise Error {
  @tools.define_tool(
    (
      {
        name: tool_name,
        description: tool_description,
        // The author-facing per-property spec; `define_tool` compiles it.
        parameters: Json::object({
          "cd": Json::object({
            "type": Json::string("string"),
            "description": Json::string(
              "Existing directory to enter. Omit to read the current directory.",
            ),
          }),
        }),
        output: (
          {
            // The author-facing value schema; `define_tool` compiles it.
            schema: Json::object({
              "type": Json::string("object"),
              "additionalProperties": Json::boolean(false),
              "properties": Json::object({
                "cwd": Json::object({
                  "type": Json::string("string"),
                  "required": Json::boolean(true),
                  "description": Json::string(
                    "Current absolute working directory.",
                  ),
                }),
              }),
            }),
            render: fn(_arguments, value) {
              let cwd = match value {
                Object(entries) =>
                  match entries.get("cwd") {
                    Some(String(path)) => path
                    _ => ""
                  }
                _ => ""
              }
              [@llm.Text({ text: cwd, })]
            },
            presentation_meta: None,
          } : @tools.ToolOutputDefinition),
        is_concurrency_safe: None,
        present_call: None,
        present_result: None,
        timeout_ms: None,
        defer_loading: false,
        finalize_content: None,
        project_content: None,
        execute: fn(arguments, exec) raise Error {
          let agent = match agent_of_scope(agents, exec.agent) {
            Some(agent) => agent
            None => raise Failure("working_directory requires an agent Session")
          }
          let cwd = match cd_argument(arguments) {
            None => service.ensure(agent)
            Some(path) => service.set(agent, path)
          }
          Json::object({ "cwd": Json::string(cwd) })
        },
      } : @tools.DefineToolOptions),
  )
}
