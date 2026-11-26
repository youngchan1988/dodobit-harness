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
/// One validated tool manifest entry.
priv struct PluginToolEntry {
  entry_id : String
  name : String
  description : String
  parameters : Json
  read_only : Bool
}

///|
/// One validated prompt-section entry. An entry with no markdown is not a
/// prompt at all, so `plugin_manifest` drops it without a warning.
priv struct PluginPromptEntry {
  entry_id : String
  order : Double
  markdown : String
}

///|
/// Decode the manifest into mount entries plus the warnings for entries that
/// were skipped. Pure: registration failures are applied on top by the mount
/// step, so this is what a test drives without a runtime.
///
/// `parameters` must be a schema object; a non-object falls back to the empty
/// object (the tool still registers, it just accepts nothing declared).
/// A prompt's entry id defaults to the plugin name; `order` defaults to 1000.
fn plugin_manifest(
  plugins : Json,
) -> (Array[PluginToolEntry], Array[PluginPromptEntry], Array[String]) {
  let tools : Array[PluginToolEntry] = []
  let prompts : Array[PluginPromptEntry] = []
  let warnings : Array[String] = []
  match plugins {
    Array(items) =>
      for item in items {
        let plugin_name = field_string(item, "name").unwrap_or("")
        match field(item, "tools") {
          Some(Array(entries)) =>
            for tool in entries {
              let entry_id = field_string(tool, "entryId").unwrap_or("")
              let name = field_string(tool, "name").unwrap_or("")
              if entry_id == "" || name == "" {
                warnings.push(
                  "plugin \{plugin_name} tool entry missing entryId/name; skipped",
                )
                continue
              }
              let parameters = match field(tool, "parameters") {
                Some(value) =>
                  match value {
                    Object(_) => value
                    _ => Json::object(Map::new())
                  }
                None => Json::object(Map::new())
              }
              tools.push({
                entry_id,
                name,
                description: field_string(tool, "description").unwrap_or(
                  "Plugin-provided tool.",
                ),
                parameters,
                read_only: field_bool(tool, "readOnly"),
              })
            }
          _ => ()
        }
        match field(item, "prompts") {
          Some(Array(entries)) =>
            for prompt in entries {
              let markdown = field_string(prompt, "markdown").unwrap_or("")
              if markdown == "" {
                continue
              }
              prompts.push({
                entry_id: field_string(prompt, "entryId").unwrap_or(plugin_name),
                order: match field_int(prompt, "order") {
                  Some(order) => order.to_double()
                  None => 1000.0
                },
                markdown,
              })
            }
          _ => ()
        }
      }
    _ => ()
  }
  (tools, prompts, warnings)
}

///|
/// Mount plugins from the manifest JSON: an array of
/// `{ name, tools: [{entryId, name, description, parameters, readOnly}],
///    prompts: [{entryId, order, markdown}] }`.
fn mount_plugins(state : HostState, plugins : Json) -> Unit raise {
  let (tools, prompts, warnings) = plugin_manifest(plugins)
  for warning in warnings {
    emit_warning(state.io, warning)
  }
  for entry in tools {
    mount_plugin_tool(state, entry)
  }
  for entry in prompts {
    mount_plugin_prompt(state, entry)
  }
}

///|
fn mount_plugin_tool(state : HostState, entry : PluginToolEntry) -> Unit raise {
  let definition = plugin_tool_definition(state.io, state.agents, entry)
  match state.tools.register(definition) {
    Ok(_) => ()
    Err(error) => {
      emit_warning(
        state.io,
        "plugin tool \"\{entry.name}\" register failed: \{error}",
      )
      return
    }
  }
  state.plugin_tools.push(entry.name)
  // readOnly tools join the approval-exempt list beside the local reads.
  if entry.read_only {
    state.readonly_tools.push(entry.name)
  }
}

///|
fn mount_plugin_prompt(
  state : HostState,
  entry : PluginPromptEntry,
) -> Unit raise {
  let section = @system_prompt.PromptSection::new(
    "plugin:\{entry.entry_id}",
    entry.order,
    @system_prompt.Static(entry.markdown),
  )
  match state.prompt.section(section) {
    Ok(_) => state.plugin_prompt_sections.push(entry.entry_id)
    Err(message) =>
      emit_warning(
        state.io,
        "plugin prompt \"\{entry.entry_id}\" register failed: \{message}",
      )
  }
}

///|
/// The host_exec fields of one plugin tool call; `local_exec` adds the `op`
/// ("plugin_tool") and the session cwd.
fn plugin_exec_fields(entry_id : String, args : Json) -> Map[String, Json] {
  let fields : Map[String, Json] = Map::new()
  fields["entryId"] = Json::string(entry_id)
  fields["args"] = args
  fields
}

///|
/// Build one plugin tool definition. Execution forwards entryId + arguments
/// through `host_exec` op "plugin_tool"; the worker resolves the pre-imported
/// handler. The manifest `parameters` field follows the same schema-spec DSL
/// the local tools declare (property map with inline required flags); the
/// output contract is the permissive `json` value spec (handlers return any
/// JSON value).
fn plugin_tool_definition(
  io : HostIo,
  agents : @agent.AgentRegistry[HostService],
  entry : PluginToolEntry,
) -> @tools.ToolDefinition raise {
  @tools.define_tool({
    name: entry.name,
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
        "plugin_tool",
        plugin_exec_fields(entry.entry_id, args),
      )
    },
  })
}
