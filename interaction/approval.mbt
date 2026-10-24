// The approval capability seam: requests, cancellation, audit, and
// per-session policy.
//
// Ported from deepseek-harness
// `packages/interaction/user-approval/src/index.ts` (336 lines) and
// `src/types.ts` (93 lines): the outcome vocabulary at `types.ts:32`, the
// audit pair declaration at `types.ts:34-60`, the answerer waterfall at
// `types.ts:78-93`, the policy vocabulary and sentences at `index.ts:56-81`,
// the state projection at `:83-109`, `setApprovalPolicy` at `:117-122`,
// the service at `:167-334` — `effectivePolicy`, `request`'s turn check and
// audit pair, `decide`'s policy precedence and containment, and
// `setPolicy`'s switch notice.
//
// # Deviations from the TS source, all deliberate
//
// **The answerer waterfall is a dedicated listener table** (`approval/
// request`), the same hosting pattern the port's other waterfalls use: the
// delivered cordis `EventValue` cannot carry the request. A listener may
// raise; the raise is contained to the fail-closed `Unavailable` outcome,
// which is the TS `decide` containment (`:306-318`).
//
// **`AbortSignal` is `CancelSignal`.** An aborted signal answers `Cancelled`
// before dispatch (`:295`); there is no abort race to win afterwards.
//
// **The outcome vocabulary parallels the tools package's seam.** The port's
// `tools` package already carries a minimal `ApprovalOutcome` for its
// execution pipeline (`tools/execution.mbt`); this package owns the full
// service vocabulary and does not depend on `tools`, keeping the dependency
// direction the TS repo had (`dsh-tools` reads `ctx.approval`). A host
// bridges the two by mapping the constructors.
//
// **The approval:policy prompt context registers through the prompt handle
// the host supplies**, the port's uniform service-threading deviation.

///|
/// The durable event recording a policy switch.
/// Source: `index.ts:31-47` the `SessionEventMap` augmentation.
pub let policy_event : String = "approval/policy"

///|
/// The durable audit event: one approval question was put.
/// Source: `types.ts:34-46`.
pub let asked_event : String = "approval/asked"

///|
/// The durable audit event: the outcome of a prior ask.
/// Source: `types.ts:47-59`.
pub let decided_event : String = "approval/decided"

///|
/// The `approvalState` projection key.
/// Source: `index.ts:90`.
pub let projection_key : String = "approvalState"

///|
/// Closed approval outcomes. Callers fail closed on `Unavailable`.
/// Source: `types.ts:32`.
pub(all) enum ApprovalOutcome {
  AllowedOnce
  Rejected
  Cancelled
  Unavailable
} derive(Eq, @debug.Debug)

///|
/// The outcome's own name.
pub fn ApprovalOutcome::name(self : ApprovalOutcome) -> String {
  match self {
    AllowedOnce => "allowed-once"
    Rejected => "rejected"
    Cancelled => "cancelled"
    Unavailable => "unavailable"
  }
}

///|
/// Every approval policy. Source: `index.ts:68`.
pub(all) enum ApprovalPolicy {
  Ask
  Never
} derive(Eq, @debug.Debug)

///|
/// The policy's own name.
pub fn ApprovalPolicy::name(self : ApprovalPolicy) -> String {
  match self {
    Ask => "ask"
    Never => "never"
  }
}

///|
/// Parse one policy name, or `None`.
pub fn approval_policy_of(name : String) -> ApprovalPolicy? {
  match name {
    "ask" => Some(Ask)
    "never" => Some(Never)
    _ => None
  }
}

///|
/// Model-facing statement for the deterministic `never` policy.
/// Source: `index.ts:74`.
pub let never_sentence : String = "Approval prompts are disabled in this session: actions that require approval are rejected automatically — do not request sandbox escalation (do not set `sandbox_permissions`)."

///|
/// Model-facing statement for an interactive policy that may fail closed.
/// Source: `index.ts:76`.
pub let ask_sentence : String = "Approval prompts are enabled in this session: operations that require approval may ask through the configured answerers; without an available answerer, the request fails closed."

///|
/// Model-facing policy names in switch notices.
/// Source: `index.ts:78-81`.
pub fn policy_notice_name(policy : ApprovalPolicy) -> String {
  match policy {
    Ask => "ask the user for approval"
    Never => "never ask the user for approval"
  }
}

///|
/// One readonly same-process permission question.
/// Source: `index.ts:128-149` `ApprovalRequest`.
pub(all) struct ApprovalRequest {
  /// The agent on whose behalf the question is asked.
  agent_id : @session.SessionId
  /// The tool the question is about.
  tool_name : String
  /// The exact tool call being decided, when the asker has one.
  call_id : @llm.ToolCallId?
  /// The asker's human-readable explanation of why it is asking.
  reason : String?
}

///|
/// Every failure the approval service raises.
pub(all) suberror ApprovalError {
  /// The request ran outside an open turn.
  OutsideTurn
  /// A session append failed before the audit pair committed.
  Session(String)
}

///|
/// The message of one approval failure.
pub fn ApprovalError::message(self : ApprovalError) -> String {
  match self {
    OutsideTurn =>
      "approval.request() outside an open turn: the approval/asked + approval/decided audit pair must be turn-enclosed (a bare event between turns is crash-tail garbage on reload). Ask from inside the turn that needs the decision."
    Session(reason) => reason
  }
}

///|
pub impl Show for ApprovalError with fn output(self, logger) {
  logger.write_string(self.message())
}

///|
/// The approval state projection: the session's policy override and
/// whether a turn is open.
/// Source: `index.ts:83-109` `ApprovalState` + `approvalStateDefinition`.
fn approval_state_schema(state : Json) -> Result[Unit, String] {
  match state {
    Object(fields) =>
      match (fields.get("policy"), fields.get("turnOpen")) {
        (Some(Null) | Some(String(_)), Some(True | False)) => Ok(())
        _ => Err("approval state must be { policy, turnOpen }")
      }
    _ => Err("approval state must be { policy, turnOpen }")
  }
}

///|
/// Read the policy name off one `approval/policy` payload.
fn payload_policy(data : Json) -> ApprovalPolicy? {
  match data {
    Object(entries) =>
      match entries.get("policy") {
        Some(String(policy)) => approval_policy_of(policy)
        _ => None
      }
    _ => None
  }
}

///|
/// Append the sole durable representation of a session policy override.
/// Source: `index.ts:117-122` `setApprovalPolicy`.
pub fn set_approval_policy(
  session : @session.Session,
  policy : ApprovalPolicy,
) -> Unit raise ApprovalError {
  let _ = session.append(
    @session.Extension(
      policy_event,
      Json::object({ "policy": Json::string(policy.name()) }),
    ),
  ) catch {
    error => raise ApprovalError::Session(error.message())
  }
}

///|
/// One answerer over the agent, the request, and the rest of the chain.
pub type ApprovalAnswerer[V] = (
  @agent.Agent[V],
  ApprovalRequest,
  () -> ApprovalOutcome raise Error,
) -> ApprovalOutcome raise Error

///|
/// The approval service: session policy before answerers, every ask and
/// outcome logged to the requesting session.
/// Source: `index.ts:167` `ApprovalService`.
pub struct ApprovalService[V] {
  priv service : @cordis.Service[V]
  priv accessor : @cordis.Context[V]
  priv projections : @session_projection.SessionProjectionRegistry[V]
  priv sessions : @session.SessionStore
  priv agents : @agent.AgentRegistry[V]
  /// The deployment's default policy for sessions without an override.
  default_policy : ApprovalPolicy
  priv answerers : Array[(Int, ApprovalAnswerer[V])]
  priv next_hook_id : Ref[Int]
  priv notice_counter : Ref[Int]
  priv warning_sink : Ref[(String) -> Unit]
}

///|
/// The service name.
pub let approval_service_name : String = "approval"

///|
/// Create one approval service over its host services.
pub fn[V] ApprovalService::new(
  ctx : @cordis.Context[V],
  projections~ : @session_projection.SessionProjectionRegistry[V],
  sessions~ : @session.SessionStore,
  agents~ : @agent.AgentRegistry[V],
  default_policy? : ApprovalPolicy = Ask,
) -> Result[ApprovalService[V], String] {
  let _ = projections.register(
    @session_projection.ProjectionDefinition::new(
      projection_key,
      approval_state_schema,
      fn(_header, _inherited) {
        Json::object({
          "policy": Json::null(),
          "turnOpen": Json::boolean(false),
        })
      },
      fn(state, event) {
        match event.data {
          Extension(name, data) if name == policy_event => {
            let policy = payload_policy(data)
            match state {
              Object(fields) =>
                match policy {
                  Some(policy) => {
                    fields["policy"] = Json::string(policy.name())
                    state
                  }
                  None => state
                }
              _ => state
            }
          }
          TurnStart(_) =>
            match state {
              Object(fields) => {
                fields["turnOpen"] = Json::boolean(true)
                state
              }
              _ => state
            }
          TurnEnd(_) =>
            match state {
              Object(fields) => {
                fields["turnOpen"] = Json::boolean(false)
                state
              }
              _ => state
            }
          _ => state
        }
      },
      state_version=1,
    ),
  ) catch {
    error => return Err(error.message())
  }
  Ok({
    service: @cordis.Service::new(ctx, approval_service_name),
    accessor: ctx,
    projections,
    sessions,
    agents,
    default_policy,
    answerers: [],
    next_hook_id: { val: 0, },
    notice_counter: { val: 0, },
    warning_sink: { val: fn(_message) { () }, },
  })
}

///|
/// Store this handle as this context's `approval` service.
pub fn[V] ApprovalService::register_service(
  self : ApprovalService[V],
  wrap : (ApprovalService[V]) -> V,
) -> Result[() -> Unit, @cordis.RegistryError] {
  self.service.register(wrap(self))
}

///|
/// Register one answerer on the `approval/request` waterfall. The
/// innermost `next` answers `Unavailable`; a raising listener is contained
/// to the same fail-closed outcome.
/// Source: `types.ts:78-93` the declaration.
pub fn[V] ApprovalService::on_request(
  self : ApprovalService[V],
  listener : ApprovalAnswerer[V],
) -> () -> Bool {
  let id = self.next_hook_id.val
  self.next_hook_id.val = id + 1
  self.answerers.push((id, listener))
  fn() -> Bool {
    let mut found = -1
    for index, hook in self.answerers {
      if found < 0 && hook.0 == id {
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
pub fn[V] ApprovalService::set_warning_sink(
  self : ApprovalService[V],
  sink : (String) -> Unit,
) -> Unit {
  self.warning_sink.val = sink
}

///|
/// The session's approval state.
fn[V] ApprovalService::state_of(
  self : ApprovalService[V],
  session : @session.Session,
) -> (ApprovalPolicy?, Bool) {
  let state = self.projections.state_of(session, projection_key) catch {
    _error => return (None, false)
  }
  match state {
    Some(Object(fields)) => {
      let policy = match fields.get("policy") {
        Some(String(name)) => approval_policy_of(name)
        _ => None
      }
      let turn_open = match fields.get("turnOpen") {
        Some(True) => true
        _ => false
      }
      (policy, turn_open)
    }
    _ => (None, false)
  }
}

///|
/// The session's effective policy: its projected override, else the
/// configured default.
/// Source: `index.ts:270-271` `effectivePolicy`.
pub fn[V] ApprovalService::effective_policy(
  self : ApprovalService[V],
  session : @session.Session,
) -> ApprovalPolicy {
  match self.state_of(session).0 {
    Some(policy) => policy
    None => self.default_policy
  }
}

///|
/// Read the session override without applying the configured default.
/// Source: `index.ts:279-281` `overrideOf`.
pub fn[V] ApprovalService::override_of(
  self : ApprovalService[V],
  session : @session.Session,
) -> ApprovalPolicy? {
  self.state_of(session).0
}

///|
/// Register the model-facing `approval:policy` context.
/// Source: `index.ts:189-201`.
pub fn[V] ApprovalService::install_context(
  self : ApprovalService[V],
  prompt : @system_prompt.SystemPrompt[V],
) -> Result[() -> Unit, String] {
  let registry = self
  prompt
  .at(self.accessor)
  .context(
    @system_prompt.PromptContext::new(
      "approval:policy",
      match prompt.get_context_order("APPROVAL_POLICY") {
        Some(order) => order
        None => 115.0
      },
      @system_prompt.Dynamic(fn(context) {
        match context.string_field(@agent.agent_id_field) {
          Some(agent_id) =>
            match registry.sessions.get(@session.session_id(agent_id)) {
              Some(session) =>
                match registry.effective_policy(session) {
                  Never => never_sentence
                  Ask => ask_sentence
                }
              None => ""
            }
          None => ""
        }
      }),
      interpolate=false,
    ),
  )
}

///|
/// Switch one live agent's policy and queue the transition notice for its
/// next model step.
/// Source: `index.ts:211-222` `setPolicy`.
pub fn[V] ApprovalService::set_policy(
  self : ApprovalService[V],
  agent : @agent.Agent[V],
  policy : ApprovalPolicy,
) -> Unit raise ApprovalError {
  let previous = self.effective_policy(agent.session)
  if previous == policy {
    return
  }
  set_approval_policy(agent.session, policy)
  self.notice_counter.val = self.notice_counter.val + 1
  let notice = @llm.create_user_message(
    id=@llm.message_id("approval-policy-" + self.notice_counter.val.to_string()),
    content=[
      @llm.Text({
        text: "The user changed the approval policy from \"" +
        policy_notice_name(previous) +
        "\" to \"" +
        policy_notice_name(policy) +
        "\".",
      }),
    ],
    source=@llm.Named("user-approval", @llm.Undeclared),
  )
  // A notice failure is warned without reverting the committed override.
  let _ = (agent.driver().inject)(notice) catch {
    error =>
      (self.warning_sink.val)(
        "approval: could not queue the policy notice: " + error.to_string(),
      )
  }
}

///|
/// Ask the composed answerers to decide one readonly request. The audit
/// pair encloses the decision; the answerer phase always produces an
/// outcome.
/// Source: `index.ts:242-261` `request` + `:293-333` `decide`.
pub fn[V] ApprovalService::request(
  self : ApprovalService[V],
  agent : @agent.Agent[V],
  tool_name : String,
  call_id? : @llm.ToolCallId,
  reason? : String,
  signal? : @agent.CancelSignal,
) -> ApprovalOutcome raise ApprovalError {
  let session = agent.session
  let (_, turn_open) = self.state_of(session)
  if !turn_open {
    raise ApprovalError::OutsideTurn
  }
  let request : ApprovalRequest = {
    agent_id: agent.id(),
    tool_name,
    call_id,
    reason,
  }
  let id = "approval-" + (self.notice_counter.val + 1).to_string()
  self.notice_counter.val = self.notice_counter.val + 1
  let asked : Map[String, Json] = Map([])
  asked["id"] = Json::string(id)
  asked["toolName"] = Json::string(tool_name)
  match call_id {
    Some(call_id) => asked["callId"] = Json::string(call_id.value)
    None => ()
  }
  match reason {
    Some(reason) => asked["reason"] = Json::string(reason)
    None => ()
  }
  let _ = session.append(@session.Extension(asked_event, Json::object(asked))) catch {
    error => raise ApprovalError::Session(error.message())
  }
  let outcome = self.decide(agent, request, signal)
  let _ = session.append(
    @session.Extension(
      decided_event,
      Json::object({
        "id": Json::string(id),
        "outcome": Json::string(outcome.name()),
      }),
    ),
  ) catch {
    error => raise ApprovalError::Session(error.message())
  }
  outcome
}

///|
/// Dispatch the answerer waterfall, contained.
/// Source: `:293-333` `decide`.
fn[V] ApprovalService::decide(
  self : ApprovalService[V],
  agent : @agent.Agent[V],
  request : ApprovalRequest,
  signal : @agent.CancelSignal?,
) -> ApprovalOutcome {
  match signal {
    Some(signal) => if signal.is_aborted() { return Cancelled }
    None => ()
  }
  // The 'never' policy is decided HERE, before any dispatch.
  if self.effective_policy(agent.session) is Never {
    return Rejected
  }
  let hooks = self.answerers.copy()
  fn run(index : Int) -> ApprovalOutcome raise Error {
    if index >= hooks.length() {
      return Unavailable
    }
    (hooks[index].1)(agent, request, fn() { run(index + 1) })
  }
  let outcome : Result[ApprovalOutcome, Error] = Ok(run(0)) catch {
    _error => Err(Failure("answerer failed"))
  }
  match outcome {
    Ok(outcome) => outcome
    // A throwing answerer fails the question closed, not the caller's tool
    // call open.
    Err(_error) => Unavailable
  }
}
