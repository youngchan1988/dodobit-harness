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

///|
/// The tool name. Source: `index.ts:84`.
pub let tool_name : String = "skill"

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
      let name = match arguments {
        Object(entries) =>
          match entries.get("name") {
            Some(String(name)) => name
            _ =>
              raise Failure("invalid skill name: expected a non-empty string")
          }
        _ => raise Failure("invalid skill name: expected a non-empty string")
      }
      if !@skill.is_skill_name(name) {
        raise Failure("invalid skill name \"" + name + "\"")
      }
      let lookup : @skill.SkillLookup = { cwd: None, }
      let scope = exec.agent
      let summary = registry
        .list(lookup, scope?)
        .find_or_empty(fn(skill) { skill.name == name })
      match summary {
        None =>
          raise Failure(
            "skill \"" + name + "\" is unknown or no longer available",
          )
        Some(summary) => {
          if !summary.invocation.model_invocable {
            raise Failure(
              "skill \"" + name + "\" is not available to the model",
            )
          }
          match registry.get(name, lookup, scope?) {
            None =>
              raise Failure(
                "skill \"" + name + "\" is unknown or no longer available",
              )
            Some(definition) =>
              Json::object({
                "name": Json::string(definition.summary.name),
                "provider": Json::string(definition.summary.provider),
                "resourceBase": resource_base_json(
                  definition.summary.resource_base,
                ),
                "content": Json::string(definition.content),
              })
          }
        }
      }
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
