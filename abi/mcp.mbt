// MCP proxy tools, mounted from the host's runtime manifest (abi_init
// config.mcp). The manifest is pre-assembled by the host main thread: one
// entry per READY mcp server with its tools/list cache; broken entries warn
// and are skipped, never failing the whole boot (plugin semantics).
//
// Every tool registers under the dsh-qualified public name
// `mcp__<server>__<rawName>` and forwards execution through the blocking
// `host_exec` seam (op "mcp_tool") to the host's async MCP client. MCP tools
// are not read-only: they join the normal approval gate beside bash.

///|
/// One validated MCP tool manifest entry.
priv struct McpToolEntry {
  server : String
  raw_name : String
  qualified : String
  description : String
  parameters : Json
}

///|
/// The dsh-qualified public tool name (`mcp__<server>__<rawName>`).
fn mcp_qualified_name(server : String, raw_name : String) -> String {
  "mcp__\{server}__\{raw_name}"
}

///|
/// Decode the manifest into mount entries plus the warnings for entries that
/// were skipped: a server entry without `server`, and a tool entry without
/// `name`. Pure, so the decode is testable without a runtime.
///
/// `parameters` is the MCP server's JSON Schema (tools/list `inputSchema`);
/// a non-object falls back to the empty object.
fn mcp_manifest(servers : Json) -> (Array[McpToolEntry], Array[String]) {
  let entries : Array[McpToolEntry] = []
  let warnings : Array[String] = []
  match servers {
    Array(items) =>
      for server in items {
        let server_name = field_string(server, "server").unwrap_or("")
        if server_name == "" {
          warnings.push("mcp manifest entry missing server name; skipped")
          continue
        }
        match field(server, "tools") {
          Some(Array(tools)) =>
            for tool in tools {
              let raw_name = field_string(tool, "name").unwrap_or("")
              if raw_name == "" {
                warnings.push(
                  "mcp server \"\{server_name}\" tool entry missing name; skipped",
                )
                continue
              }
              let parameters = match field(tool, "parameters") {
                Some(Object(_)) => field(tool, "parameters").unwrap()
                _ => Json::object(Map::new())
              }
              entries.push({
                server: server_name,
                raw_name,
                qualified: mcp_qualified_name(server_name, raw_name),
                description: field_string(tool, "description").unwrap_or(
                  "MCP-provided tool.",
                ),
                parameters,
              })
            }
          _ => ()
        }
      }
    _ => ()
  }
  (entries, warnings)
}

///|
/// Mount MCP proxy tools from the manifest JSON: an array of
/// `{ server, tools: [{name, description, parameters}] }`.
fn mount_mcp(state : HostState, servers : Json) -> Unit raise {
  let (entries, warnings) = mcp_manifest(servers)
  for warning in warnings {
    emit_warning(state.io, warning)
  }
  for entry in entries {
    mount_mcp_tool(state, entry)
  }
}

///|
fn mount_mcp_tool(state : HostState, entry : McpToolEntry) -> Unit raise {
  let definition = mcp_tool_definition(state.io, state.agents, entry)
  match state.tools.register(definition) {
    Ok(_) => state.mcp_tools.push(entry.qualified)
    Err(error) =>
      emit_warning(
        state.io,
        "mcp tool \"\{entry.qualified}\" register failed: \{error}",
      )
  }
}

///|
/// The host_exec fields of one MCP proxy call; `local_exec` adds the `op`
/// ("mcp_tool") and the session cwd. The host performs the JSON-RPC round
/// trip and joins the text blocks.
fn mcp_exec_fields(
  server : String,
  raw_name : String,
  args : Json,
) -> Map[String, Json] {
  let fields : Map[String, Json] = Map::new()
  fields["server"] = Json::string(server)
  fields["tool"] = Json::string(raw_name)
  fields["args"] = args
  fields
}

///|
/// Build one MCP proxy tool definition. Execution forwards server + raw tool
/// name + arguments through `host_exec` op "mcp_tool"; the host's async MCP
/// client performs the JSON-RPC round trip behind the blocking seam. The
/// manifest `parameters` field is the MCP server's JSON Schema
/// (tools/list inputSchema) — the permissive output contract matches the
/// plugin tools (text blocks joined host-side).
fn mcp_tool_definition(
  io : HostIo,
  agents : @agent.AgentRegistry[HostService],
  entry : McpToolEntry,
) -> @tools.ToolDefinition raise {
  @tools.define_tool({
    name: entry.qualified,
    description: entry.description,
    parameters: entry.parameters,
    output: {
      schema: Json::object({ "type": Json::string("json") }),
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
      local_exec(
        io,
        agents,
        exec.agent,
        "mcp_tool",
        mcp_exec_fields(entry.server, entry.raw_name, args),
      )
    },
  })
}
