// Agent-scoped model selection, its durable projection, and switch notices.
//
// Ported from deepseek-harness `packages/core/agent/src/model-selection.ts`
// (rc.3, `a9c006f9c3`, `e39b5f58c2`, `8151a0271d`, `6f6aeff14d`).
//
// # Deviations from the TS source, all deliberate
//
// **The selection state is `Json`.** TS keeps a typed
// `ModelSelectionProjectionState` and serializes only at checkpoint
// boundaries. The port's projection contract already carries `Json` state
// (`session_projection/types.mbt`), so `apply` / `init` / `view` work on the
// wire JSON directly and `model_selection_state_of` parses it for the
// AgentModel reader. Field names stay the TS wire names (`lastUsed`,
// `pending`, `reasoningEffort`).
//
// **`model/selection` is a `SessionEventData::Extension`.** TS declares it in
// the merge-extensible `SessionEventMap` (`types.ts:46-53`). The port's session
// enum is closed and the established convention for a package-declared event is
// `Extension` carrying the raw type name (`session/types.mbt:22-26`); the name
// is already in the known-event table (`session/known_event_types.mbt:46`), so
// it is a log-only core event there, not a plugin record.
//
// **`Model` is a capability record.** TS declares the `Model` interface and
// `AgentModel` implements it. A MoonBit trait cannot carry the captured state
// here without boxing, so the two operations are a record — the same
// substitution `Inbox` and `AgentDriver` make (`agent/types.mbt`).
// `Model::none()` is the absent capability a test or pre-model construction
// site gets; `agent_model` builds the real one over a projection reader.
//
// **The two services arrive as handles.** TS reaches the agent event family
// through the global cordis bus off `agentCtx` (`model-selection.ts:118-134`).
// The port's family is hosted on `AgentRegistry` (`agent/events.mbt`), so
// `install_model_selection` takes the registry and the owner context the
// registration belongs to. A scoped owner receives only that scope's events,
// exactly as a scoped `agentCtx.on(...)` does in TS.
//
// **The model-switch notice carries a minted message id.** TS calls
// `createUserMessage` with no id and the LLM package mints one. The delivered
// `create_user_message` takes the id as a required labelled argument
// (`llm/message.mbt`), so this module mints one from its own counter. Only
// uniqueness within a process is claimed, which is what a notice needs.

///|
/// Complete provider, model, and optional reasoning effort selected for one live
/// Agent. Source: `types.ts:81-89` `ModelSelection`.
pub(all) struct ModelSelection {
  /// Registered provider route.
  provider : String
  /// Provider-owned model id.
  model : String
  /// Adapter-owned reasoning effort, or provider/default behavior when absent.
  reasoning_effort : @llm.ReasoningEffortId?
} derive(Eq, Debug)

///|
/// Durable model-selection state for one Session. Source: `model-selection.ts:17-25`
/// `ModelSelectionProjectionState`.
pub(all) struct ModelSelectionProjectionState {
  /// Selection used by the latest recorded model request.
  last_used : ModelSelection?
  /// Later recorded selection not yet used by a matching model request.
  pending : ModelSelection?
} derive(Eq, Debug)

///|
/// Keep the derived comparisons off the type's public method surface.
pub extend ModelSelectionProjectionState with Eq::{not_equal, equal}

pub extend ModelSelectionProjectionState with @debug.Debug::{to_repr}

///|
/// Agent-owned access to the model choice for future steps.
/// Source: `runtime-types.ts:56-74` `Model`.
pub struct Model {
  /// Resolve the next step's choice; see `AgentModel.current`.
  current_fn : () -> ModelSelection?
  /// Replace the next step's complete selection; see `AgentModel.select`.
  select_fn : (ModelSelection) -> Unit raise
}

///|
/// No model capability: nothing recorded, nothing appended. Source: the
/// structural stand-in for an agent built without a driver-owned model.
pub fn Model::none() -> Model {
  { current_fn: fn() { None }, select_fn: fn(_selection) { () }, }
}

///|
/// Resolve the choice for the next step. Source: `runtime-types.ts:59-66`.
pub fn Model::current(self : Model) -> ModelSelection? {
  (self.current_fn)()
}

///|
/// Replace the next step's complete selection. Source: `runtime-types.ts:68-73`.
pub fn Model::select(self : Model, selection : ModelSelection) -> Unit raise {
  (self.select_fn)(selection)
}

///|
/// The assembly-context field carrying the captured step selection. Mirrors the
/// `AssembleContext.modelSelection` augmentation
/// (`runtime-types.ts:20-25`); the port's `AssembleContext` carries augmented
/// fields in its `fields` map (`system-prompt/types.mbt`).
pub let model_selection_field : String = "modelSelection"

///|
/// The captured step selection an assembly context carries, if any.
/// Source: the `context.modelSelection` read on the augmented `AssembleContext`.
pub fn model_selection_of_context(
  context : @system_prompt.AssembleContext,
) -> ModelSelection? {
  match context.field(model_selection_field) {
    Some(Null) | None => None
    Some(value) => model_selection_of_json(value)
  }
}

///|
/// Build a detached selection JSON object, omitting an absent effort.
/// Source: `model-selection.ts:34-36` `toSelection`.
pub fn model_selection_to_json(selection : ModelSelection) -> Json {
  let fields : Map[String, Json] = Map([
    ("provider", Json::string(selection.provider)),
    ("model", Json::string(selection.model)),
  ])
  match selection.reasoning_effort {
    Some(effort) => fields["reasoningEffort"] = Json::string(effort.value)
    None => ()
  }
  Json::object(fields)
}

///|
/// Parse one selection object. Source: `model-selection.ts:59-63`
/// `selectionSchema`.
pub fn model_selection_of_json(value : Json) -> ModelSelection? {
  match value {
    Object(fields) =>
      match (fields.get("provider"), fields.get("model")) {
        (Some(String(provider)), Some(String(model))) =>
          if provider.length() == 0 || model.length() == 0 {
            None
          } else {
            let reasoning_effort = match fields.get("reasoningEffort") {
              Some(String(effort)) =>
                if effort.length() == 0 {
                  return None
                } else {
                  Some(@llm.reasoning_effort_id(effort))
                }
              None | Some(Null) => None
              Some(_) => return None
            }
            Some({ provider, model, reasoning_effort, })
          }
        _ => None
      }
    _ => None
  }
}

///|
/// Compare provider and model without comparing reasoning effort.
/// Source: `model-selection.ts:46-48` `sameRoute`.
fn same_route(left : ModelSelection, right : ModelSelection) -> Bool {
  left.provider == right.provider && left.model == right.model
}

///|
/// Compare complete selections, treating absent effort as its own value.
/// Source: `model-selection.ts:57-62` `sameModelSelection`.
fn same_model_selection(
  left : ModelSelection?,
  right : ModelSelection?,
) -> Bool {
  match (left, right) {
    (None, None) => true
    (Some(left), Some(right)) => left == right
    _ => false
  }
}

///|
/// How one route is named relative to another: bare model when both share a
/// provider, `provider/model` otherwise. Source: `model-selection.ts:107-109`
/// `routeLabel`.
fn route_label(route : ModelSelection, other : ModelSelection) -> String {
  if route.provider == other.provider {
    route.model
  } else {
    route.provider + "/" + route.model
  }
}

///|
/// The durable user-role notice a provider/model change appends to the next
/// admitted request. Source: `model-selection.ts:111-123` `modelSwitchNotice`.
///
/// The notice source stands in structurally: TS declares a dedicated
/// `model-selection` message-source kind through module augmentation of
/// `MessageSourceMap`, and the port's closed `MessageSource` keeps the
/// producer-tagged stand-in instead — `Named("model-selection", Notice(summary))`,
/// which names the same plugin and the same summary.
fn model_switch_notice(
  previous : @llm.LlmCallConfig,
  selected : ModelSelection,
) -> @llm.Message {
  let previous_selection : ModelSelection = {
    provider: previous.provider,
    model: previous.model,
    reasoning_effort: previous.reasoning_effort,
  }
  let from = route_label(previous_selection, selected)
  let to = route_label(selected, previous_selection)
  let text = "[model changed: assistant turns above this point were generated by " +
    from +
    "; the session continues with " +
    to +
    "]"
  @llm.create_user_message(
    id=mint_notice_id(),
    content=[@llm.Text(@llm.TextBlock::{ text, })],
    source=@llm.Named(
      "model-selection",
      @llm.Notice(@llm.bound_context_summary(from + " → " + to)),
    ),
  )
}

///|
/// The next notice id.
let notice_counter : Ref[Int] = { val: 0, }

///|
/// Mint one unique notice message id.
fn mint_notice_id() -> @llm.MessageId {
  notice_counter.val = notice_counter.val + 1
  @llm.message_id("model-selection-notice-" + notice_counter.val.to_string())
}

///|
/// Selection a recorded request used, omitting an effort the adapter defaulted.
/// Source: `model-selection.ts:65-67` `selectionOfHeader`.
fn model_selection_of_header(header : @session.EpochHeader) -> ModelSelection {
  let reasoning_effort = match header.adapter_defaults {
    Some(defaults) =>
      if defaults.reasoning_effort {
        None
      } else {
        header.config.reasoning_effort
      }
    None => header.config.reasoning_effort
  }
  {
    provider: header.config.provider,
    model: header.config.model,
    reasoning_effort,
  }
}

// ---------------------------------------------------------------------------
// The `modelSelection` projection.
// ---------------------------------------------------------------------------

///|
/// Serialize one state cell.
fn model_selection_state_json(
  last_used : ModelSelection?,
  pending : ModelSelection?,
) -> Json {
  let last_used_json = match last_used {
    Some(selection) => model_selection_to_json(selection)
    None => Json::null()
  }
  let pending_json = match pending {
    Some(selection) => model_selection_to_json(selection)
    None => Json::null()
  }
  Json::object({ "lastUsed": last_used_json, "pending": pending_json })
}

///|
/// Parse one selection slot: `null`/absent is no selection.
fn model_selection_slot(
  fields : Map[String, Json],
  name : String,
) -> ModelSelection? {
  match fields.get(name) {
    None | Some(Null) => None
    Some(value) => model_selection_of_json(value)
  }
}

///|
/// Read one projection cell.
pub fn model_selection_state_of(value : Json) -> ModelSelectionProjectionState {
  match value {
    Object(fields) =>
      {
        last_used: model_selection_slot(fields, "lastUsed"),
        pending: model_selection_slot(fields, "pending"),
      }
    _ => { last_used: None, pending: None, }
  }
}

///|
/// Accept one persisted model-selection cell.
/// Source: `model-selection.ts:59-63` — the `stateSchema` of the definition.
pub fn validate_model_selection_state(value : Json) -> Result[Unit, String] {
  let fields = match value {
    Object(fields) => fields
    _ => return Err("modelSelection state must be an object")
  }
  let slot = fn(name : String) -> Result[Unit, String] {
    match fields.get(name) {
      None | Some(Null) => Ok(())
      Some(found) =>
        if model_selection_of_json(found) is Some(_) {
          Ok(())
        } else {
          Err("modelSelection." + name + " must be a selection or null")
        }
    }
  }
  match slot("lastUsed") {
    Err(message) => return Err(message)
    Ok(_) => ()
  }
  slot("pending")
}

///|
/// Accept one model-selection wire view.
/// Source: `model-selection.ts:92-95` — the `viewSchema` of the definition.
pub fn validate_model_selection_view(value : Json) -> Result[Unit, String] {
  let fields = match value {
    Object(fields) => fields
    _ => return Err("modelSelection view must be an object")
  }
  let slot = fn(name : String) -> Result[Unit, String] {
    match fields.get(name) {
      None | Some(Null) => Ok(())
      Some(found) =>
        if model_selection_of_json(found) is Some(_) {
          Ok(())
        } else {
          Err("modelSelection." + name + " must be a selection or null")
        }
    }
  }
  match slot("lastUsed") {
    Err(message) => return Err(message)
    Ok(_) => ()
  }
  slot("next")
}

///|
/// The cell's initial value.
/// Source: `model-selection.ts:86` — `init: () => ({ lastUsed: null, pending: null })`.
pub fn model_selection_initial_state() -> Json {
  model_selection_state_json(None, None)
}

///|
/// Session selection fold: recorded selections become the pending choice, and
/// each request header retires a matching one. An unchanged state returns the
/// same JSON reference. Source: `model-selection.ts:87-98` `apply`.
pub fn apply_model_selection_state(
  state : Json,
  event : @session.SessionEvent,
) -> Json {
  match state {
    Object(_) => ()
    _ => return state
  }
  match event.data {
    @session.Extension("model/selection", data) =>
      match model_selection_of_json(data) {
        Some(selection) => {
          let current = model_selection_state_of(state)
          if same_model_selection(current.pending, Some(selection)) {
            state
          } else {
            model_selection_state_json(current.last_used, Some(selection))
          }
        }
        None => state
      }
    @session.RequestHeader(data) => {
      let last_used = model_selection_of_header(data.header)
      let current = model_selection_state_of(state)
      let pending = if same_model_selection(current.pending, Some(last_used)) {
        None
      } else {
        current.pending
      }
      if same_model_selection(current.last_used, Some(last_used)) &&
        same_model_selection(pending, current.pending) {
        state
      } else {
        model_selection_state_json(Some(last_used), pending)
      }
    }
    _ => state
  }
}

///|
/// The wire view: the latest request route and the route the next step uses.
/// Source: `model-selection.ts:94-95` — `view`.
pub fn model_selection_wire_view(state : Json) -> Json {
  match state {
    Object(fields) => {
      let last_used = match fields.get("lastUsed") {
        Some(value) => value
        None => Json::null()
      }
      let pending = match fields.get("pending") {
        Some(value) => value
        None => Json::null()
      }
      let next = match pending {
        Null => last_used
        _ => pending
      }
      Json::object({ "lastUsed": last_used, "next": next })
    }
    _ => Json::object({ "lastUsed": Json::null(), "next": Json::null() })
  }
}

///|
/// Durable recorded model selection for the next model step and the latest
/// request. Source: `model-selection.ts:80-98` `modelSelectionProjectionDefinition`
/// (`key: 'modelSelection'`, `stateVersion: 3`).
pub fn model_selection_projection_definition() -> @session_projection.ProjectionDefinition {
  @session_projection.ProjectionDefinition::new(
    "modelSelection",
    validate_model_selection_state,
    fn(_header, _inherited) { model_selection_initial_state() },
    fn(state, event) { apply_model_selection_state(state, event) },
    wire=@session_projection.ProjectionWire::new(
      validate_model_selection_view,
      fn(state) { model_selection_wire_view(state) },
    ),
    state_version=3,
  )
}

// ---------------------------------------------------------------------------
// AgentModel.
// ---------------------------------------------------------------------------

///|
/// Read and record one Agent's model choices without resolving adapter
/// defaults. Source: `model-selection.ts:100-131` `AgentModel`.
///
/// @param read_state - driver-owned reader for this Session's selection
///   projection cell.
/// @param session - Session receiving durable model selections.
/// @param options - live route fallback until a selection or request is
///   recorded.
/// @returns the agent-scoped `Model` capability.
pub fn agent_model(
  read_state : () -> Json,
  session : @session.Session,
  options : AgentOptions,
) -> Model {
  let recorded = fn() -> ModelSelection? {
    let state = model_selection_state_of(read_state())
    match state.pending {
      Some(selection) => Some(selection)
      None => state.last_used
    }
  }
  {
    current_fn: fn() {
      match recorded() {
        Some(selection) => Some(selection)
        None =>
          match (options.provider, options.model) {
            (Some(provider), Some(model)) =>
              Some({
                provider,
                model,
                reasoning_effort: options.reasoning_effort,
              })
            _ => None
          }
      }
    },
    select_fn: fn(selection) raise {
      if !same_model_selection(recorded(), Some(selection)) {
        let _ = session.append(
          @session.Extension(
            "model/selection",
            model_selection_to_json(selection),
          ),
        )
      }
    },
  }
}

// ---------------------------------------------------------------------------
// Switch notices.
// ---------------------------------------------------------------------------

///|
/// Append a model-switch notice when the step's fixed route differs from the
/// last request header. Effort-only changes and empty no-request decisions add
/// no notice; a failure before header persistence repeats it on the next step.
/// Install in the selected Agent's unpublished setup scope.
/// Source: `model-selection.ts:132-160` `installModelSelection`.
///
/// @param registry - the agent event family the pre-step listener registers on.
/// @param owner - the context the registration belongs to; a scoped owner
///   receives only that scope's agent events.
/// @returns the disposer for the registration.
pub fn[V] install_model_selection(
  registry : AgentRegistry[V],
  owner : @cordis.Context[V],
) -> () -> Bool {
  registry.on_pre_step(
    fn(agent, payload, next) {
      let decision = next()
      match decision {
        Reject => decision
        Enter(enter) =>
          // The loop skips an empty first step and an emptied offered
          // continuation.
          if payload.signal.is_aborted() ||
            (
              enter.messages.is_empty() &&
              (payload.step == 1 || payload.messages.length() > 0)
            ) {
            decision
          } else {
            match agent.session().request_header() {
              None => decision
              Some(header) =>
                if same_route(payload.model_selection, {
                    provider: header.config.provider,
                    model: header.config.model,
                    reasoning_effort: header.config.reasoning_effort,
                  }) {
                  decision
                } else {
                  let messages = enter.messages.copy()
                  messages.push(
                    model_switch_notice(header.config, payload.model_selection),
                  )
                  Enter({ ..enter, messages, })
                }
            }
          }
      }
    },
    owner,
    prepend=true,
  )
}
