// The model-facing ask-user tool over the user-questions service.
//
// Ported from deepseek-harness
// `packages/interaction/tool-ask-user/src/index.ts` (the legacy blocking
// tool): the registration — name, the `questions` array parameter, the
// answers output contract, and the handler's ask delegation — plus the
// skipped-answer guidance `src/timed.ts` exports and both descriptions
// compose. The `timed` mode (`src/timed.ts`) is not ported; see
// `questions.mbt`'s header for the timed-window deviation.
//
// # Deviations from the TS source, all deliberate
//
// **The caller's agent resolves through the registry from the run
// context's scope key** — the same port-wide shape every agent-bound tool
// uses (`ToolRunContext.agent` carries the scope key).
//
// **No signal.** The TS handler forwarded `exec.signal` into the ask; the
// port's run context carries none.

///|
/// The tool name. Source: `index.ts:39`.
pub let ask_user_tool_name : String = "ask_user_question"

///|
/// The model-facing meaning of a skipped answer item, shared by the blocking
/// and timed descriptions.
/// Source: `timed.ts` `skippedAnswerGuidance`.
pub let skipped_answer_guidance : String = "An answer item with empty selected and no custom means the user skipped that question: continue without it, do not ask it again, and do not treat the skip as permission."

///|
/// The tool description. Source: `index.ts:36` (base) + `timed.ts`
/// `skippedAnswerGuidance`.
pub let ask_user_tool_description : String = "Ask the user a concise question when you need confirmation, a choice, or missing information before proceeding. " +
  skipped_answer_guidance

///|
/// Build the `ask_user_question` tool over one service.
/// Source: `:38-118`.
pub fn[V] ask_user_tool(
  service : UserQuestionService[V],
  agents~ : @agent.AgentRegistry[V],
) -> @tools.ToolDefinition raise Error {
  @tools.define_tool({
    name: ask_user_tool_name,
    description: ask_user_tool_description,
    parameters: Json::object({
      "questions": Json::object({
        "type": Json::string("array"),
        "required": Json::boolean(true),
        "description": Json::string(
          "Questions to ask the user before continuing.",
        ),
        "items": Json::object({
          "type": Json::string("object"),
          "additionalProperties": Json::boolean(true),
          "properties": Json::object({
            "id": Json::object({
              "type": Json::string("string"),
              "required": Json::boolean(true),
              "description": Json::string(
                "Stable id for this question; echoed in the answer.",
              ),
            }),
            "question": Json::object({
              "type": Json::string("string"),
              "required": Json::boolean(true),
              "description": Json::string(
                "The specific question to ask the user.",
              ),
            }),
            "header": Json::object({
              "type": Json::string("string"),
              "description": Json::string(
                "Optional short heading for the question, such as \"Confirm\" or \"Choose Mode\".",
              ),
            }),
            "options": Json::object({
              "type": Json::string("array"),
              "description": Json::string(
                "Optional choices to show the user. If you recommend one, put it first and append \"(Recommended)\" to that label.",
              ),
              "items": Json::object({
                "type": Json::string("object"),
                "additionalProperties": Json::boolean(true),
                "properties": Json::object({
                  "label": Json::object({
                    "type": Json::string("string"),
                    "required": Json::boolean(true),
                    "description": Json::string(
                      "Short user-facing option label.",
                    ),
                  }),
                  "description": Json::object({
                    "type": Json::string("string"),
                    "description": Json::string(
                      "One sentence explaining the tradeoff or impact.",
                    ),
                  }),
                }),
              }),
            }),
            "multi_select": Json::object({
              "type": Json::string("boolean"),
              "description": Json::string(
                "Whether the user may select more than one option. Defaults to false.",
              ),
            }),
          }),
        }),
      }),
    }),
    output: {
      schema: Json::object({
        "type": Json::string("object"),
        "additionalProperties": Json::boolean(false),
        "properties": Json::object({
          "answers": Json::object({
            "type": Json::string("array"),
            "required": Json::boolean(true),
            "items": Json::object({
              "type": Json::string("object"),
              "additionalProperties": Json::boolean(false),
              "properties": Json::object({
                "id": Json::object({
                  "type": Json::string("string"),
                  "required": Json::boolean(true),
                }),
                "selected": Json::object({
                  "type": Json::string("array"),
                  "required": Json::boolean(true),
                  "items": Json::object({ "type": Json::string("string") }),
                }),
                "custom": Json::object({ "type": Json::string("string") }),
              }),
            }),
          }),
        }),
      }),
      render: fn(_arguments, value) {
        [@llm.Text({ text: value.stringify(), })]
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
      let questions = parse_questions(arguments)
      if questions.length() == 0 {
        raise Failure("ask_user_question requires at least one question")
      }
      let agent = match agent_of_scope(agents, exec.agent) {
        Some(agent) => agent
        None =>
          raise Failure(
            "ask_user_question requires the exact live calling agent",
          )
      }
      let result = service.ask(agent, questions)
      Json::object({
        "answers": Json::array(
          result.answers.map(fn(answer) {
            let fields : Map[String, Json] = Map([])
            fields["id"] = Json::string(answer.id)
            fields["selected"] = Json::array(
              answer.selected.map(fn(label) { Json::string(label) }),
            )
            match answer.custom {
              Some(custom) => fields["custom"] = Json::string(custom)
              None => ()
            }
            Json::object(fields)
          }),
        ),
      })
    },
  })
}

///|
/// Parse the tool's question array from validated arguments.
fn parse_questions(arguments : Json) -> Array[AskQuestion] {
  let questions : Array[AskQuestion] = []
  match arguments {
    Object(entries) =>
      match entries.get("questions") {
        Some(Array(items)) =>
          for item in items {
            match item {
              Object(fields) => {
                let id = match fields.get("id") {
                  Some(String(id)) => id
                  _ => continue
                }
                let question = match fields.get("question") {
                  Some(String(question)) => question
                  _ => continue
                }
                let options : Array[AskOption] = []
                match fields.get("options") {
                  Some(Array(option_items)) =>
                    for option in option_items {
                      match option {
                        Object(option_fields) =>
                          match option_fields.get("label") {
                            Some(String(label)) =>
                              options.push({
                                label,
                                description: match
                                  option_fields.get("description") {
                                  Some(String(description)) => Some(description)
                                  _ => None
                                },
                              })
                            _ => ()
                          }
                        _ => ()
                      }
                    }
                  _ => ()
                }
                questions.push({
                  id,
                  question,
                  detail: None,
                  header: match fields.get("header") {
                    Some(String(header)) => Some(header)
                    _ => None
                  },
                  options,
                  multi_select: match fields.get("multi_select") {
                    Some(True) => true
                    _ => false
                  },
                  intent: None,
                })
              }
              _ => ()
            }
          }
        _ => ()
      }
    _ => ()
  }
  questions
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
