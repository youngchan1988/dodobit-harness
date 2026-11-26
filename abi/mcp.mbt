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
/// Mount MCP proxy tools from the manifest JSON: an array of
/// `{ server, tools: [{name, description, parameters}] }`.
fn mount_mcp(state : HostState, servers : Json) -> Unit raise {
  match servers {
    Array(items) =>
      for item in items {
        mount_mcp_server(state, item)
      }
    _ => ()
  }
}

///|
fn mount_mcp_server(state : HostState, server : Json) -> Unit raise {
  let server_name = field_string(server, "server").unwrap_or("")
  if server_name == "" {
    emit_warning("mcp manifest entry missing server name; skipped")
    return
  }
  match field(server, "tools") {
    Some(Array(tools)) =>
      for tool in tools {
        mount_mcp_tool(state, server_name, tool)
      }
    _ => ()
  }
}

///|
fn mount_mcp_tool(
  state : HostState,
  server_name : String,
  tool : Json,
) -> Unit raise {
  let raw_name = field_string(tool, "name").unwrap_or("")
  if raw_name == "" {
    emit_warning("mcp server \"\{server_name}\" tool entry missing name; skipped")
    return
  }
  let qualified = "mcp__\{server_name}__\{raw_name}"
  let description = field_string(tool, "description")
    .unwrap_or("MCP-provided tool.")
  let parameters = match field(tool, "parameters") {
    Some(Object(_)) => field(tool, "parameters").unwrap()
    _ => Json::object(Map::new())
  }
  let definition = mcp_tool_definition(
    state.agents,
    server_name,
    raw_name,
    qualified,
    description,
    parameters,
  )
  match state.tools.register(definition) {
    Ok(_) => state.mcp_tools.push(qualified)
    Err(error) =>
      emit_warning("mcp tool \"\{qualified}\" register failed: \{error}")
  }
}

///|
/// Build one MCP proxy tool definition. Execution forwards server + raw tool
/// name + arguments through `host_exec` op "mcp_tool"; the host's async MCP
/// client performs the JSON-RPC round trip behind the blocking seam. The
/// manifest `parameters` field is the MCP server's JSON Schema
/// (tools/list inputSchema) — the permissive output contract matches the
/// plugin tools (text blocks joined host-side).
fn mcp_tool_definition(
  agents : @agent.AgentRegistry[HostService],
  server_name : String,
  raw_name : String,
  qualified : String,
  description : String,
  parameters : Json,
) -> @tools.ToolDefinition raise {
  @tools.define_tool({
    name: qualified,
    description,
    parameters,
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
      let fields : Map[String, Json] = Map::new()
      fields["server"] = Json::string(server_name)
      fields["tool"] = Json::string(raw_name)
      fields["args"] = args
      local_exec(agents, exec.agent, "mcp_tool", fields)
    },
  })
}
