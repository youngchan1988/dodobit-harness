// Plugin-contributed tools and prompt sections, mounted from the host's
// runtime manifest (abi_init config.plugins). The manifest is pre-assembled by
// the Node worker: enabled, entry-enabled plugins only, prompt markdown files
// already read in, skill directories handled host-side through skill_roots.
//
// Failure policy mirrors the restore path: a broken entry warns and is
// skipped, never failing the whole boot. Tool execution rides the same
// blocking `host_exec` seam as the local tools (op "plugin_tool"), with the
// worker pre-importing each handler so the call stays synchronous.
//
// Deviations from the dsh reference, all deliberate:
// - Plugins here are declarative packages (dodobit.plugin.json) instead of
//   cordis bundles: the injection surface is tools / prompt sections /
//   skills, not arbitrary context services.
// - Handler bodies run Node-side synchronously (JSON in / JSON out); the
//   async cordis apply(ctx) contract has no counterpart.

///|
/// Mount plugins from the manifest JSON: an array of
/// `{ name, tools: [{entryId, name, description, parameters, readOnly}],
///    prompts: [{entryId, order, markdown}] }`.
fn mount_plugins(state : HostState, plugins : Json) -> Unit raise {
  match plugins {
    Array(items) =>
      for item in items {
        mount_plugin(state, item)
      }
    _ => ()
  }
}

///|
fn mount_plugin(state : HostState, plugin : Json) -> Unit raise {
  let name = field_string(plugin, "name").unwrap_or("")
  match field(plugin, "tools") {
    Some(Array(tools)) =>
      for tool in tools {
        mount_plugin_tool(state, name, tool)
      }
    _ => ()
  }
  match field(plugin, "prompts") {
    Some(Array(prompts)) =>
      for prompt in prompts {
        mount_plugin_prompt(state, name, prompt)
      }
    _ => ()
  }
}

///|
fn mount_plugin_tool(
  state : HostState,
  plugin_name : String,
  tool : Json,
) -> Unit raise {
  let entry_id = field_string(tool, "entryId").unwrap_or("")
  let name = field_string(tool, "name").unwrap_or("")
  if entry_id == "" || name == "" {
    emit_warning("plugin \{plugin_name} tool entry missing entryId/name; skipped")
    return
  }
  let description = field_string(tool, "description")
    .unwrap_or("Plugin-provided tool.")
  let parameters = match field(tool, "parameters") {
    Some(value) =>
      match value {
        Object(_) => value
        _ => Json::object(Map::new())
      }
    None => Json::object(Map::new())
  }
  let read_only = field_bool(tool, "readOnly")
  let definition = plugin_tool_definition(
    state.agents,
    entry_id,
    name,
    description,
    parameters,
  )
  match state.tools.register(definition) {
    Ok(_) => ()
    Err(error) => {
      emit_warning("plugin tool \"\{name}\" register failed: \{error}")
      return
    }
  }
  state.plugin_tools.push(name)
  // readOnly tools join the approval-exempt list beside the local reads.
  if read_only {
    local_readonly_tools.push(name)
  }
}

///|
fn mount_plugin_prompt(
  state : HostState,
  plugin_name : String,
  prompt : Json,
) -> Unit raise {
  let markdown = field_string(prompt, "markdown").unwrap_or("")
  if markdown == "" {
    return
  }
  let entry_id = field_string(prompt, "entryId").unwrap_or(plugin_name)
  let order = match field_int(prompt, "order") {
    Some(order) => order.to_double()
    None => 1000.0
  }
  let section = @system_prompt.PromptSection::new(
    "plugin:\{entry_id}",
    order,
    @system_prompt.Static(markdown),
  )
  match state.prompt.section(section) {
    Ok(_) => state.plugin_prompt_sections.push(entry_id)
    Err(message) =>
      emit_warning("plugin prompt \"\{entry_id}\" register failed: \{message}")
  }
}

///|
/// Build one plugin tool definition. Execution forwards entryId + arguments
/// through `host_exec` op "plugin_tool"; the worker resolves the pre-imported
/// handler. The manifest `parameters` field follows the same schema-spec DSL
/// the local tools declare (property map with inline required flags); the
/// output contract is the permissive `json` value spec (handlers return any
/// JSON value).
fn plugin_tool_definition(
  agents : @agent.AgentRegistry[HostService],
  entry_id : String,
  name : String,
  description : String,
  parameters : Json,
) -> @tools.ToolDefinition raise {
  @tools.define_tool({
    name,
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
      fields["entryId"] = Json::string(entry_id)
      fields["args"] = args
      local_exec(agents, exec.agent, "plugin_tool", fields)
    },
  })
}
