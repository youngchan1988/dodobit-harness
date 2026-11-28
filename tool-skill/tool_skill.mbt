// The model-facing skill loader tool.
//
// Ported from deepseek-harness `packages/skill/tool-skill/src/index.ts`
// (433 lines): the tool registration at `:82-153` — name, the single
// required `name` parameter, the output contract with the resource-base
// oneOf, and the handler's validate/find/check/load path.
//
// # Deviations from the TS source, all deliberate
//
// **The durable session catalog is not ported.** TS also registered a
// `catalog`-form context whose entries mirrored the rendered lines and
// republished it when the visible set changed (`SkillCatalogSource`,
// `:30-77`); that publication is wired through the system-prompt context
// registration the host owns, and the entries it records ride the
// `skill-catalog` message source. The port's host composes catalogs from
// `SkillRegistry::list` directly.
//
// **No working-directory lookup.** The TS handler resolved the caller's
// cwd through `ctx.workingDirectory.ensure` (`:138`); the port's tool
// takes the cwd its caller already holds.
//
// **Coded failures cross the tool boundary as `HarnessError`.** Upstream's
// `skill` tool throws `ToolArgsError` for a malformed name and `SkillError`
// for an unknown or non-model-invocable skill (0.2.3-alpha.2). The port
// raises the shared `SkillError` with the same codes and re-expresses it as
// the tool-result vocabulary's `HarnessError` (name `HarnessError`, same
// code) because MoonBit has no error subclassing; the message is unchanged.
//
// **`excludedSkills` is not ported.** Upstream's new config hides exact
// names from the catalog, named loads, and user invocations; it exists for
// plugin bundles and profiles that scope Creator skills. This port has no
// plugin bundle/profile config, and its catalog and user-invocation
// surfaces are host-owned (`abi/skill_catalog.mbt`), so the exclusion list
// would have no producer.

///|
/// The tool name. Source: `index.ts:84`.
pub let tool_name : String = "skill"

///|
/// Re-express one raised `SkillError` as the tool result's `HarnessError`,
/// keeping its code; other failures pass through unchanged.
fn[T] with_skill_error(action : () -> T raise Error) -> T raise Error {
  action() catch {
    error =>
      match @skill.skill_error_info(error) {
        Some((message, code)) => raise @llm.harness_error(message, code)
        None => raise error
      }
  }
}

///|
/// The tool description. Source: `index.ts:85`.
pub let tool_description : String = "Load the full instructions for a skill. Call it before acting on a task that names or clearly matches a skill in the session skill catalog."

///|
/// Build the `skill` tool over one registry.
/// Source: `:82-153` the registration.
pub fn[V] skill_tool(
  registry : @skill.SkillRegistry[V],
) -> @tools.ToolDefinition raise Error {
  @tools.define_tool({
    name: tool_name,
    description: tool_description,
    parameters: Json::object({
      "name": Json::object({
        "type": Json::string("string"),
        "required": Json::boolean(true),
        "description": Json::string(
          "The exact skill name from the available skills list.",
        ),
      }),
    }),
    output: {
      schema: Json::object({
        "type": Json::string("object"),
        "additionalProperties": Json::boolean(false),
        "properties": Json::object({
          "name": Json::object({
            "type": Json::string("string"),
            "required": Json::boolean(true),
          }),
          "provider": Json::object({
            "type": Json::string("string"),
            "required": Json::boolean(true),
          }),
          "resourceBase": Json::object({
            "oneOf": Json::array([
              Json::object({
                "type": Json::string("object"),
                "additionalProperties": Json::boolean(false),
                "properties": Json::object({
                  "kind": Json::object({
                    "type": Json::string("string"),
                    "required": Json::boolean(true),
                    "const": Json::string("directory"),
                  }),
                  "path": Json::object({
                    "type": Json::string("string"),
                    "required": Json::boolean(true),
                  }),
                }),
              }),
              Json::object({
                "type": Json::string("object"),
                "additionalProperties": Json::boolean(false),
                "properties": Json::object({
                  "kind": Json::object({
                    "type": Json::string("string"),
                    "required": Json::boolean(true),
                    "const": Json::string("url"),
                  }),
                  "url": Json::object({
                    "type": Json::string("string"),
                    "required": Json::boolean(true),
                  }),
                }),
              }),
              Json::object({
                "type": Json::string("object"),
                "additionalProperties": Json::boolean(false),
                "properties": Json::object({
                  "kind": Json::object({
                    "type": Json::string("string"),
                    "required": Json::boolean(true),
                    "const": Json::string("opaque"),
                  }),
                  "description": Json::object({
                    "type": Json::string("string"),
                    "required": Json::boolean(true),
                  }),
                }),
              }),
            ]),
          }),
          "content": Json::object({
            "type": Json::string("string"),
            "required": Json::boolean(true),
          }),
        }),
      }),
      render: fn(_arguments, value) {
        [@llm.Text({ text: render_tool_value(value), })]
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
    execute: fn(arguments, exec) raise Error {
      with_skill_error(fn() raise {
        let name = match arguments {
          Object(entries) =>
            match entries.get("name") {
              Some(String(name)) => name
              _ =>
                raise @tools.ToolArgsError([
                  "invalid skill name: expected a non-empty string",
                ])
            }
          _ =>
            raise @tools.ToolArgsError([
              "invalid skill name: expected a non-empty string",
            ])
        }
        if !@skill.is_skill_name(name) {
          raise @tools.ToolArgsError(["invalid skill name \"" + name + "\""])
        }
        let lookup : @skill.SkillLookup = { cwd: None, }
        let scope = exec.agent
        let summary = match
          registry
          .list(lookup, scope?)
          .find_or_empty(fn(skill) { skill.name == name }) {
          Some(summary) => summary
          None => raise @skill.NotFound(name)
        }
        if !summary.invocation.model_invocable {
          raise @skill.NotModelInvocable(name)
        }
        let definition = match registry.get(name, lookup, scope?) {
          Some(definition) => definition
          None => raise @skill.NotFound(name)
        }
        // The definition that actually loads decides model invocation, not
        // the summary it was listed under.
        if !definition.summary.invocation.model_invocable {
          raise @skill.NotModelInvocable(name)
        }
        Json::object({
          "name": Json::string(definition.summary.name),
          "provider": Json::string(definition.summary.provider),
          "resourceBase": resource_base_json(definition.summary.resource_base),
          "content": Json::string(definition.content),
        })
      })
    },
  })
}

///|
/// Render the tool's own result value back through the canonical shape.
fn render_tool_value(value : Json) -> String {
  let name = match value {
    Object(fields) =>
      match fields.get("name") {
        Some(String(name)) => name
        _ => ""
      }
    _ => ""
  }
  let provider = match value {
    Object(fields) =>
      match fields.get("provider") {
        Some(String(provider)) => provider
        _ => ""
      }
    _ => ""
  }
  let content = match value {
    Object(fields) =>
      match fields.get("content") {
        Some(String(content)) => content
        _ => ""
      }
    _ => ""
  }
  @skill.render_skill_content(name, provider, None, content)
}

///|
/// Serialize one resource base for the tool's output.
fn resource_base_json(base : @skill.SkillResourceBase?) -> Json {
  match base {
    None => Json::null()
    Some(@skill.Directory(path)) =>
      Json::object({
        "kind": Json::string("directory"),
        "path": Json::string(path),
      })
    Some(@skill.Url(url)) =>
      Json::object({ "kind": Json::string("url"), "url": Json::string(url) })
    Some(@skill.Opaque(description)) =>
      Json::object({
        "kind": Json::string("opaque"),
        "description": Json::string(description),
      })
  }
}

///|
/// Find the first matching element, or `None`.
fn[T] Array::find_or_empty(self : Array[T], predicate : (T) -> Bool) -> T? {
  for element in self {
    if predicate(element) {
      return Some(element)
    }
  }
  None
}
