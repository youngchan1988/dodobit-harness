// The user-questions capability seam: a UI-backed service for pausing an
// agent tool call until the human answers.
//
// Ported from deepseek-harness
// `packages/interaction/user-questions/src/index.ts` (365 lines) and
// `src/types.ts` (124 lines): the question/option/answer vocabulary at
// `types.ts:9-77`, the ask-time intent validation at `index.ts:292-340`
// (the option-label coverage, the approval-intent constraints), the
// answerer waterfall dispatch at `:341-353`, and `answer`'s batch
// validation at `:170-211`.
//
// # Deviations from the TS source, all deliberate
//
// **`ask` is synchronous.** The answerer waterfall must answer in the
// call; a composition with no answerer raises `NoProvider` where TS's
// promise rejected with the same code. The timed window (`askTimed`,
// `TimedQuestionWait`, `timed.ts`) has no synchronous counterpart: there
// is no foreground window to close, so it is not ported and the
// `userQuestion` projection that reconstructed pending timed calls from
// the log travels with it.
//
// **`answer` reads a service-held registry, not the projection.** TS read
// the continued questions from the durable projection; the port keeps the
// questions each `ask` named in memory keyed by agent session and call
// id, and the reply is steered through the agent driver with the
// `user-question-reply` source tag. A process restart loses the registry
// (the durable projection was the TS answer to that; the timed calls it
// tracked are the unported half).
//
// **`assertLiveRoot` is the exact live instance plus the subagent origin.**
// The exact-live check (`:137-150`) resolves the agent in the registry. The
// delegated-caller arm now reads the Session header instead of runtime
// ownership chains: a live agent whose Session has `origin: subagent` is
// refused with `DELEGATED_CALLER`, while a historical ordinary fork that
// retains parent metadata asks normally.
//
// **Answerer failures are typed.** An answerer that raises ends the chain: the
// port answers `PROVIDER_ERROR` with the raised message, upstream's
// classification of a value that is not a `HarnessError`. The port's answerer
// seam carries no signal, so the `ASK_ABORTED` conversion and the
// preserved-coded-error arm have no producer here.

///|
/// One selectable answer offered to the user.
/// Source: `types.ts:9` `AskUserQuestionOption`.
pub(all) struct AskOption {
  /// User-facing label.
  label : String
  /// Optional extra context rendered by capable UIs.
  description : String?
} derive(Eq, @debug.Debug)

///|
/// A caller-declared presentation intent.
/// Source: `types.ts:24-57` `AskUserQuestionIntent`.
pub(all) enum AskIntent {
  /// A plan submitted for review: the approve label, and the logged tool
  /// call whose arguments contain the plan.
  PlanReview(String, @llm.ToolCallId?)
  /// A blocking permission decision: the approve label, the reject label,
  /// and the optional persistent-grant label.
  Approval(String, String, String?)
} derive(Eq, @debug.Debug)

///|
/// One question in a user-questions request.
/// Source: `types.ts:60-77` `AskUserQuestionItem`.
pub(all) struct AskQuestion {
  /// Stable caller-provided question id, echoed in the answer.
  id : String
  /// The question to display.
  question : String
  /// Optional supporting detail.
  detail : String?
  /// Optional short heading/group label.
  header : String?
  /// Optional choices the UI can render as a menu.
  options : Array[AskOption]
  /// Whether more than one option may be selected.
  multi_select : Bool
  /// Optional presentation intent.
  intent : AskIntent?
} derive(Eq, @debug.Debug)

///|
/// Answer to one question.
/// Source: `types.ts:79-85` `AskUserQuestionAnswerItem`.
pub(all) struct AskAnswerItem {
  /// The answered question id.
  id : String
  /// Selected option labels.
  selected : Array[String]
  /// Optional free-text "Other" answer.
  custom : String?
} derive(Eq, @debug.Debug)

///|
/// The human's answer.
/// Source: `types.ts:88-90` `AskUserQuestionAnswer`.
pub(all) struct AskAnswer {
  /// Structured answers keyed by question id.
  answers : Array[AskAnswerItem]
} derive(Eq, @debug.Debug)

///|
/// Stable error taxonomy for user-questions failures.
/// Source: `index.ts:46-51` `UserQuestionError`.
pub(all) suberror UserQuestionError {
  /// `ask` received no questions.
  EmptyQuestions
  /// An intent names labels its own options do not carry, or an approval
  /// intent violates its fixed-shape constraints.
  BadIntent(String)
  /// No answerer accepted the request.
  NoProvider
  /// An answerer failed with a value outside this taxonomy.
  ProviderError(String)
  /// The answer batch does not name each question exactly once.
  BadAnswer(String)
  /// A reply is already queued for this question.
  ReplyQueued
  /// The calling agent is not the registry's exact live instance.
  CallerNotLive
  /// The calling agent's Session has subagent origin.
  DelegatedCaller
}

///|
/// The code of one user-questions failure.
pub fn UserQuestionError::code(self : UserQuestionError) -> String {
  match self {
    EmptyQuestions => "EMPTY_QUESTIONS"
    BadIntent(_) => "BAD_INTENT"
    NoProvider => "NO_PROVIDER"
    ProviderError(_) => "PROVIDER_ERROR"
    BadAnswer(_) => "BAD_ANSWER"
    ReplyQueued => "REPLY_QUEUED"
    CallerNotLive => "CALLER_NOT_LIVE"
    DelegatedCaller => "DELEGATED_CALLER"
  }
}

///|
/// The message of one user-questions failure.
pub fn UserQuestionError::message(self : UserQuestionError) -> String {
  match self {
    EmptyQuestions => "ask_user_question requires at least one question"
    BadIntent(reason) => reason
    NoProvider => "no user-questions answerer accepted the request"
    ProviderError(reason) => reason
    BadAnswer(reason) => reason
    ReplyQueued => "a reply is already queued for this question"
    CallerNotLive =>
      "human interaction requires the exact live calling agent when an agent is supplied"
    DelegatedCaller =>
      "human interaction is unavailable while the calling agent is owned by another live agent; include the unresolved question or decision in the child agent's final result"
  }
}

///|
pub impl Show for UserQuestionError with fn output(self, logger) {
  logger.write_string(self.message())
}

///|
/// One registered ask answerer: `Ok(Some)` claims the request, `Ok(None)`
/// delegates to the next answerer, and a raise ends the chain as
/// `PROVIDER_ERROR`.
pub type AskAnswerer[V] = (@agent.Agent[V], Array[AskQuestion]) -> AskAnswer? raise Error

///|
/// The `ctx.userQuestions` service: validation plus the scoped answerer
/// chain.
/// Source: `index.ts:79` `UserQuestionService`, reduced per the header's
/// deviations.
pub struct UserQuestionService[V] {
  priv service : @cordis.Service[V]
  priv agents : @agent.AgentRegistry[V]
  priv answerers : Array[(Int, AskAnswerer[V])]
  priv next_hook_id : Ref[Int]
  /// The questions each ask named, keyed by agent session id then call id.
  priv asked : @util.KeyedValues[
    String,
    @util.KeyedValues[String, Array[AskQuestion]],
  ]
  priv reply_counter : Ref[Int]
  priv warning_sink : Ref[(String) -> Unit]
}

///|
/// The service name.
pub let user_questions_service_name : String = "userQuestions"

///|
/// Create one user-questions service.
pub fn[V] UserQuestionService::new(
  ctx : @cordis.Context[V],
  agents~ : @agent.AgentRegistry[V],
) -> UserQuestionService[V] {
  {
    service: @cordis.Service::new(ctx, user_questions_service_name),
    agents,
    answerers: [],
    next_hook_id: { val: 0, },
    asked: @util.KeyedValues::new(),
    reply_counter: { val: 0, },
    warning_sink: { val: fn(_message) { () }, },
  }
}

///|
/// Store this handle as this context's `userQuestions` service.
pub fn[V] UserQuestionService::register_service(
  self : UserQuestionService[V],
  wrap : (UserQuestionService[V]) -> V,
) -> Result[() -> Unit, @cordis.RegistryError] {
  self.service.register(wrap(self))
}

///|
/// Register one answerer; the first to return `Ok` claims the request.
pub fn[V] UserQuestionService::on_request(
  self : UserQuestionService[V],
  answerer : AskAnswerer[V],
) -> () -> Bool {
  let id = self.next_hook_id.val
  self.next_hook_id.val = id + 1
  self.answerers.push((id, answerer))
  fn() -> Bool {
    let mut found = -1
    for index, entry in self.answerers {
      if found < 0 && entry.0 == id {
        found = index
      }
    }
    if found < 0 {
      false
    } else {
      let _ = self.answerers.remove(found)
      true
    }
  }
}

///|
/// Route contained failures to one sink.
pub fn[V] UserQuestionService::set_warning_sink(
  self : UserQuestionService[V],
  sink : (String) -> Unit,
) -> Unit {
  self.warning_sink.val = sink
}

///|
/// The two caller gates: the registry's exact live instance, then the
/// Session's declared origin. Source: `:137-150` `assertLiveRoot`.
fn[V] UserQuestionService::assert_live_root(
  self : UserQuestionService[V],
  agent : @agent.Agent[V],
) -> Unit raise UserQuestionError {
  match self.agents.get(agent.id()) {
    Some(live) => if live.identity() != agent.identity() { raise CallerNotLive }
    None => raise CallerNotLive
  }
  match agent.session.header.origin {
    Some(@session.Subagent) => raise DelegatedCaller
    _ => ()
  }
}

///|
/// Ask the scoped answerer chain and return the human's answer.
/// Source: `index.ts:292-362` `ask` — the validation half verbatim, the
/// dispatch synchronous. An answerer that raises ends the chain and its
/// message answers `PROVIDER_ERROR`.
pub fn[V] UserQuestionService::ask(
  self : UserQuestionService[V],
  agent : @agent.Agent[V],
  questions : Array[AskQuestion],
) -> AskAnswer raise UserQuestionError {
  self.assert_live_root(agent)
  if questions.length() == 0 {
    raise EmptyQuestions
  }
  for question in questions {
    validate_question(question, questions.length())
  }
  let answerers = self.answerers.copy()
  let mut claimed : AskAnswer? = None
  for entry in answerers {
    let outcome : Result[AskAnswer?, UserQuestionError] = Ok(
      (entry.1)(agent, questions),
    ) catch {
      Failure(message) => Err(ProviderError(message))
      error => Err(ProviderError(error.to_string()))
    }
    match outcome {
      Ok(Some(answer)) => {
        claimed = Some(answer)
        break
      }
      Ok(None) => ()
      Err(error) => raise error
    }
  }
  match claimed {
    Some(answer) => {
      // Remember the questions this call named for a later `answer`.
      let per_agent = match self.asked.get(agent.id().value) {
        Some(per_agent) => per_agent
        None => {
          let fresh : @util.KeyedValues[String, Array[AskQuestion]] = @util.KeyedValues::new()
          self.asked.set(agent.id().value, fresh)
          fresh
        }
      }
      per_agent.set("last-ask", questions)
      answer
    }
    None => raise NoProvider
  }
}

///|
/// The per-question validation: intent labels must name options, and an
/// approval intent carries fixed-shape constraints.
/// Source: `:301-340`.
fn validate_question(
  question : AskQuestion,
  request_length : Int,
) -> Unit raise UserQuestionError {
  let intent = match question.intent {
    None => return
    Some(intent) => intent
  }
  match intent {
    PlanReview(approve, _call_id) => {
      if !question.options.some(fn(option) { option.label == approve }) {
        raise BadIntent(
          "question " +
          question.id +
          " declares intent plan-review whose approve label \"" +
          approve +
          "\" names none of its options",
        )
      }
      if question.detail == None {
        raise BadIntent(
          "question " +
          question.id +
          " declares intent plan-review without the detail it reviews",
        )
      }
    }
    Approval(approve, reject, always) => {
      let labels : Array[String] = [approve, reject]
      match always {
        Some(always) => labels.push(always)
        None => ()
      }
      for label in labels {
        if !question.options.some(fn(option) { option.label == label }) {
          raise BadIntent(
            "question " +
            question.id +
            " declares intent approval whose action label \"" +
            label +
            "\" names none of its options",
          )
        }
      }
      if question.detail == None {
        raise BadIntent(
          "question " +
          question.id +
          " declares intent approval without the scope detail it requires",
        )
      }
      if request_length != 1 {
        raise BadIntent(
          "approval presentation requires one question; received " +
          request_length.to_string(),
        )
      }
      if question.multi_select {
        raise BadIntent(
          "approval question " + question.id + " does not support multiSelect",
        )
      }
      let distinct : Array[String] = []
      for label in labels {
        if !distinct.contains(label) {
          distinct.push(label)
        }
      }
      if distinct.length() != labels.length() {
        raise BadIntent(
          "approval question " +
          question.id +
          " requires distinct action labels",
        )
      }
      if question.options.length() != labels.length() {
        raise BadIntent(
          "approval question " +
          question.id +
          " requires " +
          labels.length().to_string() +
          " options matching its actions",
        )
      }
    }
  }
}

///|
/// Whether an array has a matching element.
fn[T] Array::some(self : Array[T], predicate : (T) -> Bool) -> Bool {
  for element in self {
    if predicate(element) {
      return true
    }
  }
  false
}

///|
/// Answer a previously asked question: validate the batch against the
/// remembered questions and steer the reply into the agent as a user
/// message.
/// Source: `:170-211` `answer`, over the in-memory registry.
pub fn[V] UserQuestionService::answer(
  self : UserQuestionService[V],
  agent : @agent.Agent[V],
  call_id : @llm.ToolCallId,
  answer : AskAnswer,
) -> Result[Bool, UserQuestionError] {
  self.assert_live_root(agent) catch {
    error => return Err(error)
  }
  let questions = match self.asked.get(agent.id().value) {
    Some(per_agent) =>
      match per_agent.get(call_id.value) {
        Some(questions) => questions
        None =>
          match per_agent.get("last-ask") {
            Some(questions) => questions
            None => return Ok(false)
          }
      }
    None => return Ok(false)
  }
  // The batch must name each question of the call exactly once.
  let answered : Array[String] = []
  for item in answer.answers {
    answered.push(item.id)
  }
  let distinct : Array[String] = []
  for id in answered {
    if !distinct.contains(id) {
      distinct.push(id)
    }
  }
  if distinct.length() != answered.length() ||
    questions.length() != answer.answers.length() {
    return Err(
      BadAnswer(
        "the answer batch for " +
        call_id.value +
        " must name each of its " +
        questions.length().to_string() +
        " questions exactly once",
      ),
    )
  }
  for question in questions {
    if !distinct.contains(question.id) {
      return Err(
        BadAnswer(
          "the answer batch for " +
          call_id.value +
          " must name each of its " +
          questions.length().to_string() +
          " questions exactly once",
        ),
      )
    }
  }
  self.reply_counter.val = self.reply_counter.val + 1
  let payload = Json::object({
    "kind": Json::string("answer_to_pending_question"),
    "tool": Json::string("ask_user_question"),
    "callId": Json::string(call_id.value),
    "answers": Json::array(
      answer.answers.map(fn(item) {
        let fields : Map[String, Json] = Map([])
        fields["id"] = Json::string(item.id)
        fields["selected"] = Json::array(
          item.selected.map(fn(label) { Json::string(label) }),
        )
        match item.custom {
          Some(custom) => fields["custom"] = Json::string(custom)
          None => ()
        }
        Json::object(fields)
      }),
    ),
  })
  let message = @llm.create_user_message(
    id=@llm.message_id(
      "user-question-reply-" + self.reply_counter.val.to_string(),
    ),
    content=[@llm.Text({ text: payload.stringify(), })],
    source=@llm.Named("user-question-reply", @llm.Undeclared),
  )
  let outcome : Result[Unit, Error] = Ok((agent.driver().steer)(message)) catch {
    error => Err(error)
  }
  match outcome {
    Ok(_) => Ok(true)
    Err(error) => {
      (self.warning_sink.val)(
        "user-questions: reply delivery failed: " + error.to_string(),
      )
      Ok(true)
    }
  }
}
