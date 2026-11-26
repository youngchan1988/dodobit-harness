// Model-facing delegation through one configured subagent provider.
//
// Ported from deepseek-harness
// `packages/subagent/tool-subagent/src/index.ts` (442 lines): the provider
// wording at `:110-141`, the tool registration at `:220-260` — the
// `description` and `prompt` parameters with provider-dependent wording —
// and the handler's capability checks and activation start.
//
// # Deviations from the TS source, all deliberate
//
// **The tool returns the child id, not the awaited result.** TS awaited
// the activation's result promise; a synchronous port cannot park on the
// child's execution, so the handler starts the managed activation and
// returns `{ child_id }` — the child's run is host-driven through its
// driver, and the lifecycle publication names the terminal edge.
//
// **Model selection, preset selection, and their state are not ported.**
// The `provider`/`model`/`reasoning_effort` fields, the
// `list_subagent_models` tool, and the model-selection projection belong
// to the async runtime's route resolution; the port's children take the
// host's child defaults.
//
// **`cwd` is not forwarded.** The child session inherits the parent's
// header directory; a working-directory change belongs to the child's own
// first request through the working-directory service.
//
// **Coded failures cross the tool boundary as `HarnessError`.** Upstream
// attaches the `SubagentError` code to the tool result (`aa90f0be56`); the
// port re-expresses the same code through the tool-result vocabulary's
// `HarnessError` because MoonBit has no error subclassing, as the skill and
// jobs tools do. The message is unchanged, and uncoded failures pass through.
//
// **The receipt stays the child id.** Upstream now returns the admitted name
// (`{kind: 'activation', name}`) because `send_message` resolves names; the
// port has no name resolution, so the durable child id remains the receipt
// and the name rides the activation and catalog instead.

///|
/// The default tool name. Source: `index.ts:88` the schema default.
pub let tool_name : String = "subagent"

///|
/// Model-facing wording from the provider's conversation-history
/// descriptor.
/// Source: `:110-141` `providerWording`.
pub fn provider_wording(inherits_conversation : Bool) -> (String, String) {
  if inherits_conversation {
    (
      "Delegate a task to a subagent that inherits this conversation: a child agent seeded with all completed turns so far (it does not see the current in-flight turn). Use this when the subtask builds on this conversation's context — a follow-up analysis, a review, a continuation — without consuming this conversation's context for the work itself. You receive its result, not its intermediate steps.",
      "The task for the subagent. It already sees this conversation's completed turns, so build on them freely and state only what is new.",
    )
  } else {
    (
      "Delegate a self-contained task to a subagent (a separate agent that works in its own context) to offload focused, independent work — research, a scoped implementation, an analysis — so it does not consume this conversation's context. The subagent returns its result, not its intermediate steps.",
      "The complete, self-contained task for the subagent. It does not share this conversation's context, so include everything it needs.",
    )
  }
}

///|
/// Re-express one raised `SubagentError` as the tool result's `HarnessError`,
/// keeping its code; other failures pass through unchanged.
fn[T] with_subagent_error(action : () -> T raise Error) -> T raise Error {
  action() catch {
    error =>
      match @subagent.subagent_error_info(error) {
        Some((message, code)) => raise @llm.harness_error(message, code)
        None => raise error
      }
  }
}

///|
/// Build the `subagent` tool over one runtime and provider.
/// Source: `:220-260` the registration.
pub fn[V] subagent_tool(
  runtime : @subagent.SubagentRuntime[V],
  provider_name~ : String,
  tool_name? : String = tool_name,
  agents~ : @agent.AgentRegistry[V],
) -> @tools.ToolDefinition raise Error {
  let provider = match runtime.get_provider(provider_name) {
    Some(provider) => provider
    None =>
      raise Failure(
        "no subagent provider registered for \"" + provider_name + "\"",
      )
  }
  let wording = provider_wording(provider.inherits_parent_context)
  @tools.define_tool({
    name: tool_name,
    description: wording.0,
    parameters: Json::object({
      "description": Json::object({
        "type": Json::string("string"),
        "required": Json::boolean(true),
        "description": Json::string(
          "A short (3-5 word) description of the delegated task, for display.",
        ),
      }),
      "name": Json::object({
        "type": Json::string("string"),
        "description": Json::string(
          "Optional short name for the subagent, unique among the subagents you create: lower-case letters, digits, and hyphens, starting with a letter, at most 32 characters; lead is reserved for the root agent. Omitted names default to agent-1, agent-2, and so on.",
        ),
      }),
      "prompt": Json::object({
        "type": Json::string("string"),
        "required": Json::boolean(true),
        "description": Json::string(wording.1),
      }),
    }),
    output: {
      schema: Json::object({
        "type": Json::string("object"),
        "additionalProperties": Json::boolean(false),
        "properties": Json::object({
          "child_id": Json::object({
            "type": Json::string("string"),
            "required": Json::boolean(true),
            "description": Json::string("The started child agent's session id."),
          }),
        }),
      }),
      render: fn(_arguments, value) {
        let child_id = match value {
          Object(fields) =>
            match fields.get("child_id") {
              Some(String(id)) => id
              _ => ""
            }
          _ => ""
        }
        [
          @llm.Text({
            text: "Subagent started: " +
            child_id +
            ". Its result arrives with its completion.",
          }),
        ]
      },
      presentation_meta: None,
    },
    is_concurrency_safe: Some(fn(_arguments) { true }),
    present_call: None,
    present_result: None,
    timeout_ms: None,
    defer_loading: false,
    finalize_content: None,
    project_content: None,
    execute: fn(arguments, exec) raise Error {
      let description = match arguments {
        Object(fields) =>
          match fields.get("description") {
            Some(String(description)) => description
            _ => raise Failure("description is required")
          }
        _ => raise Failure("description is required")
      }
      let name = match arguments {
        Object(fields) =>
          match fields.get("name") {
            None => None
            Some(String(name)) => Some(name)
            Some(_) => raise @tools.ToolArgsError(["name must be a string"])
          }
        _ => None
      }
      let prompt = match arguments {
        Object(fields) =>
          match fields.get("prompt") {
            Some(String(prompt)) => prompt
            _ => raise Failure("prompt is required")
          }
        _ => raise Failure("prompt is required")
      }
      let parent = match agent_of_scope(agents, exec.agent) {
        Some(agent) => agent
        None =>
          raise Failure(
            "subagent delegation requires the exact live calling agent",
          )
      }
      let activation = with_subagent_error(fn() raise Error {
        runtime.start_activation(provider_name, description, {
          parent,
          prompt: [@llm.Text({ text: prompt, })],
          label: Some(description),
          name,
          child_id: None,
          max_depth: Some(1),
        })
      })
      Json::object({ "child_id": Json::string(activation.child_id.value) })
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
