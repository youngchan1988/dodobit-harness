// Agent-scoped dispatch and prompt-assembly helpers.
//
// Ported from deepseek-harness `packages/core/agent/src/dispatch.ts` (176 lines).
//
// # Deviations from the TS source, all deliberate
//
// **The dispatcher is bound to the registry, not to a bare `Context`.** TS's
// `agentEvents(ctx, agent)` takes any context of the app and reaches the global
// cordis event bus through it (`dispatch.ts:107`). The port's family is hosted
// on `AgentRegistry` (see `agent/events.mbt`), so that service is the receiver.
// The carrier, the fused subject, and the three dispatch modes are unchanged.
//
// **The subject fusion is structural.** TS rebuilds one payload per dispatch by
// spreading the caller's payload and then assigning `agent` so a structurally
// acceptable payload carrying its own `agent` field cannot override the injected
// subject (`dispatch.ts:113-118`). Here the container hands the subject to the
// listener as its own parameter, so there is no field for a payload to override
// — the same guarantee without the spread.
//
// **`assembleContextFor` carries the agent identity as an extension field.**
// `runtime-types.ts:17-23` merges an optional `agent: Agent` into
// `AssembleContext` by declaration merging. The delivered `AssembleContext`
// replaces that slot with an explicit JSON `fields` map
// (`system-prompt/types.mbt:45-52`), and a live `Agent` is not JSON. What the
// field is *read* for is the scope identity the assembly must agree with
// (`"When present, scope must identify the same agent"`), so the port writes
// that identity — `agent.identity` — under `agentIdentity`. A reader that needs
// the live agent resolves it from the registry by `agentId`.
//
// **`signal` is a `CancelSignal`.** `dispatch.ts:175` spreads the optional
// `AbortSignal` into the assembly context; the delivered `AssembleContext`
// dropped its signal field entirely for the synchronous port
// (`system-prompt/types.mbt:19-22`), so the parameter is accepted for call-site
// compatibility and has nowhere to go. It is dropped, and this comment is the
// statement of that.

///|
/// The extension field naming the agent one assembly belongs to.
/// Source: `runtime-types.ts:20` — the `agent?: Agent` member.
pub let agent_identity_field : String = "agentIdentity"

///|
/// The extension field naming that agent's session id.
/// Source: `runtime-types.ts:20` — the field a reader resolves the live agent
/// from, since a live `Agent` cannot be stored as JSON.
pub let agent_id_field : String = "agentId"

///|
/// The fused dispatcher for one agent: every method dispatches the named
/// agent-subject event with the agent's scope carrier as the routing receiver
/// and the agent itself as the subject.
/// Source: `dispatch.ts:54-82` `AgentEventDispatch`.
pub struct AgentEventDispatch[V] {
  registry : AgentRegistry[V]
  agent : Agent[V]
  /// The carrier the loop builds once and reuses, so hot-path dispatches do not
  /// allocate one per event.
  carrier : @scope.ScopeCarrier[V]
}

///|
/// Build a dispatcher that couples the agent subject to its scope carrier.
/// Source: `dispatch.ts:107-149` `agentEvents`.
///
/// The carrier defaults to `agent_carrier(agent)`, the port of
/// `scopeTarget(agent, agent)`; a caller that dispatches repeatedly for the same
/// agent passes the carrier it built once.
pub fn[V] agent_events(
  registry : AgentRegistry[V],
  agent : Agent[V],
  carrier? : @scope.ScopeCarrier[V],
) -> AgentEventDispatch[V] {
  let carrier = match carrier {
    Some(carrier) => carrier
    None => agent_carrier(agent)
  }
  { registry, agent, carrier, }
}

///|
/// The scope carrier this dispatcher routes through.
pub fn[V] AgentEventDispatch::carrier(
  self : AgentEventDispatch[V],
) -> @scope.ScopeCarrier[V] {
  self.carrier
}

///|
/// Fire-and-forget notification in the agent's scope. Every visible listener is
/// invoked; failures are contained per listener, so a notification cannot veto
/// lifecycle progress or starve a later observer.
/// Source: `dispatch.ts:120-137`.
pub fn[V] AgentEventDispatch::emit(
  self : AgentEventDispatch[V],
  notification : AgentNotification,
) -> Unit {
  // The dispatcher owns the name: callers hand it a payload, and this is the
  // one place that turns that payload into the event it dispatches under.
  self.registry
  .notification_bus()
  .notify(notification.event_name(), self.carrier, self.agent, notification)
}

///|
/// Awaited in-order dispatch in the agent's scope.
/// Source: `dispatch.ts:138-142`.
pub fn[V] AgentEventDispatch::await_serial(
  self : AgentEventDispatch[V],
  event : AgentSerialEvent,
) -> Result[Unit, String] {
  self.registry.serial_bus().await_serial(self.carrier, self.agent, event)
}

///|
/// Around-middleware dispatch of `agent/pre-step` in the agent's scope.
/// Source: `dispatch.ts:143-147`.
///
/// The declared event parameters already end with the `next` callback, so
/// `default` is the innermost continuation the listener chain wraps.
pub fn[V] AgentEventDispatch::waterfall_pre_step(
  self : AgentEventDispatch[V],
  payload : PreStepPayload,
  default : () -> PreStepDecision,
) -> Result[PreStepDecision, String] {
  self.registry
  .pre_step_waterfall()
  .dispatch("agent/pre-step", self.carrier, self.agent, payload, default)
}

///|
/// Around-middleware dispatch of `agent/request` in the agent's scope.
/// Source: `dispatch.ts:143-147`.
pub fn[V] AgentEventDispatch::waterfall_request(
  self : AgentEventDispatch[V],
  payload : RequestPayload,
  default : () -> @llm.LlmCallConfig,
) -> Result[@llm.LlmCallConfig, String] {
  self.registry
  .request_waterfall()
  .dispatch("agent/request", self.carrier, self.agent, payload, default)
}

///|
/// Around-middleware dispatch of `agent/request-error` in the agent's scope.
/// Source: `dispatch.ts:143-147`.
pub fn[V] AgentEventDispatch::waterfall_request_error(
  self : AgentEventDispatch[V],
  payload : RequestErrorPayload,
  default : () -> RequestErrorAction?,
) -> Result[RequestErrorAction?, String] {
  self.registry
  .request_error_waterfall()
  .dispatch("agent/request-error", self.carrier, self.agent, payload, default)
}

///|
/// Emit one contained agent notification without building a retained
/// dispatcher. Source: `dispatch.ts:158-165` `emitAgentEvent`.
pub fn[V] emit_agent_event(
  registry : AgentRegistry[V],
  agent : Agent[V],
  notification : AgentNotification,
) -> Unit {
  agent_events(registry, agent).emit(notification)
}

///|
/// Emit one contained serial agent event without building a retained
/// dispatcher. Source: `dispatch.ts:158-165` — the same "no dispatcher
/// retained" rule, on the serial half of the family.
pub fn[V] emit_serial_agent_event(
  registry : AgentRegistry[V],
  agent : Agent[V],
  event : AgentSerialEvent,
) -> Result[Unit, String] {
  agent_events(registry, agent).await_serial(event)
}

///|
/// Build the prompt assembly context with agent, Session, and scope set
/// together, so agent-scoped prompt and tool contributions cannot be silently
/// omitted and admission compares against the Session the assembly is for.
/// Source: `dispatch.ts:174-176` `assembleContextFor`.
pub fn[V] assemble_context_for(
  agent : Agent[V],
  signal? : CancelSignal,
  model_selection? : ModelSelection,
) -> @system_prompt.AssembleContext {
  let _ = signal
  let base = match @scope.scope_of(agent.ctx()) {
    Some(key) => @system_prompt.AssembleContext::for_scope(key)
    // A root-session agent owns no scope key. TS still routes such an assembly
    // to the agent's own (unkeyed) carrier; the delivered `AssembleContext`
    // spells "unkeyed" as the absent scope, so that is what it gets.
    None => @system_prompt.AssembleContext::none()
  }
  let context = base
    .with_session(agent.session())
    .with_field(
      agent_identity_field,
      Json::number(agent.identity().to_double()),
    )
    .with_field(agent_id_field, Json::string(agent.id().value))
  match model_selection {
    Some(selection) =>
      context.with_field(
        model_selection_field,
        model_selection_to_json(selection),
      )
    None => context
  }
}
