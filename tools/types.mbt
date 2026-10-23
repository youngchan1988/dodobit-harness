// Durable Tool event vocabulary shared with type-only consumers, plus the
// tool-definition vocabulary the schema DSL is written against.
//
// Ported from deepseek-harness `packages/core/tools/src/types.ts` (60 lines),
// complemented by the `ToolDefinition` members of `src/index.ts` (see below).
//
// Deviations from the TS source, all deliberate:
//
// - The module augmentation at `types.ts:27` (`declare module
//   '@deepseek-ai/dsh-session/types'` registering `tool/ptc-dispatch-start`
//   and `tool/ptc-dispatch` on `SessionEventMap`) has no counterpart. The port
//   registers session event types in a closed vocabulary owned by
//   `session/known_event_types.mbt`, which already lists both names
//   (`known_event_types.mbt:52`), and carries every payload a package outside
//   `session/` declares as `SessionEventData::Extension`. So the two payload
//   structs below are this package's declaration of those extensions, and no
//   augmentation is needed to make the names known.
// - `PtcDispatchEventData extends PtcDispatchStartEventData` is flattened.
//   MoonBit structs do not inherit, so the five base fields are repeated;
//   `to_dispatch_start` is the narrowing the TS structural subtype gave for
//   free, for a consumer that pairs the two events by `subCallId`.
// - `arguments: unknown` becomes `Json`. The event is appended after the
//   arguments cross the JSON-normalization boundary (`types.ts:33` says the
//   payload can "never fail on payload shape"), so the wire value is JSON; the
//   port makes that the declared type instead of an unchecked cast.
//
// The second section is NOT from `types.ts`. `defineTool` returns and accepts
// values whose TS types are declared in `src/index.ts` — `ToolDefinition`,
// `ToolOutputDefinition`, `ToolRunContext` — and a DSL cannot be ported without
// the vocabulary its signatures are written in. The earlier stages declared
// only the carriers the DSL reads and forwards; the execution stage completed
// them, so `ToolRunContext` now carries the eight execution fields plus
// `deferContext`/`concludeTurn`, and `ToolDefinition` carries
// `finalizeContent`, `projectContent` and `deferLoading`. `ToolExecution`'s
// own token/parent/agent live in `registry.mbt`, and the `ToolExecutionResult`
// envelope lives in `execution.mbt`. The two presenters are declared here —
// stage 8 landed `presentation.mbt`, so `presentCall` / `presentResult` have
// the view vocabulary they return, and they join `ToolDefinition` as optional
// closures beside every other tool callback. See `schema.mbt` for how
// `defineTool` wraps the presenters and forwards the finalizer, the
// projector and `deferLoading`.

///|
/// Payload recorded when one nested PTC mode Tool dispatch starts.
/// Source: `types.ts:11` `PtcDispatchStartEventData`.
pub(all) struct PtcDispatchStartEventData {
  root_call_id : @llm.ToolCallId
  parent_call_id : @llm.ToolCallId
  sub_call_id : @llm.ToolCallId
  name : String
  /// The exact JSON-normalized argument value dispatched, normalized BEFORE
  /// dispatch.
  arguments : Json
} derive(Eq, Debug)

///|
/// Failure identity and raw user-facing detail carried outside model-facing
/// content. Source: `types.ts:24` — the inline `error` object type.
pub(all) struct PtcDispatchFailureIdentity {
  name : String
  code : String
  reason : String?
} derive(Eq, Debug)

///|
/// Payload recorded when one nested PTC mode Tool dispatch settles.
/// Source: `types.ts:20` `PtcDispatchEventData` (flattened — see the file
/// header).
pub(all) struct PtcDispatchEventData {
  root_call_id : @llm.ToolCallId
  parent_call_id : @llm.ToolCallId
  sub_call_id : @llm.ToolCallId
  name : String
  arguments : Json
  is_error : Bool
  content : Array[@llm.ContentBlock]
  /// Replayable tool-owned presentation metadata, separate from model
  /// content. Added upstream at `types.ts:24` (`meta?: JsonValue`); absent
  /// when the tool declared no projector.
  meta : Json?
  /// Optional failure identity and raw user-facing detail, outside
  /// model-facing content.
  failure : PtcDispatchFailureIdentity?
} derive(Eq, Debug)

///|
/// The pairing half of one settle event — the five fields the matching
/// `tool/ptc-dispatch-start` for the same `subCallId` carries.
/// Source: `types.ts:20` — the `extends` clause, which a consumer reads back
/// off the same object.
pub fn PtcDispatchEventData::to_dispatch_start(
  self : PtcDispatchEventData,
) -> PtcDispatchStartEventData {
  {
    root_call_id: self.root_call_id,
    parent_call_id: self.parent_call_id,
    sub_call_id: self.sub_call_id,
    name: self.name,
    arguments: self.arguments,
  }
}

///|
/// Tool-owned canonical output contract used after the body returns a JSON
/// value. Source: `index.ts:203` `ToolOutputDefinition`.
///
/// `presentationMeta` is ported in full: its projection is plain JSON, so it
/// needs no vocabulary from a later stage. `render` is the render projection
/// the DSL forwards verbatim.
pub(all) struct ToolOutputDefinition {
  /// Raw supported JSON Schema enforced against every successful canonical
  /// value.
  schema : Json
  /// Pure projection from validated arguments and value to Native/model
  /// content.
  render : (Json, Json) -> Array[@llm.ContentBlock]
  /// Pure replayable presentation projection for native and nested calls.
  /// Absent when the tool declared none. (Upstream 0.2.1 removed the
  /// top-level-only gate at `index.ts:1850`; see `create_success_result`.)
  presentation_meta : ((Json, Json) -> Json)?
}

///|
/// Runtime context handed to a tool implementation.
///
/// Source: `index.ts:401` `ToolRunContext`. TS extends the registry's
/// `ToolExecution` and adds `deferContext`/`concludeTurn`. MoonBit structs do
/// not inherit, so the eight execution fields are repeated here — the same
/// flattening `ToolExecution` performs against `ToolExecutionInput` and
/// `PtcDispatchEventData` performs against its start payload. The two closures
/// are the registry behaviour stages 1–5 deferred to this stage: `defer_context`
/// ferries a nested-dispatch context back to the outer result, and
/// `conclude_turn` marks a successful result terminal for the turn. Both write
/// to the pipeline's own per-call record, which is why this carrier is built
/// only by the execution pipeline.
///
/// `derive(Eq, Debug)` is dropped: a struct holding two closures can derive
/// neither, and TS compares these objects by identity rather than by value.
pub(all) struct ToolRunContext {
  /// The call being executed.
  call_id : @llm.ToolCallId
  /// Root model-requested call owning this execution tree.
  root_call_id : @llm.ToolCallId
  /// The dispatched tool name.
  name : String
  /// Binding-time tool schema for a PTC inner call; never logged.
  schema : @llm.ToolSchema?
  /// The materialized, detached argument snapshot this call runs under.
  arguments : Json
  /// The agent on whose behalf the call runs (set by the agent loop).
  agent : @scope.ScopeKey?
  /// Opaque token of the enclosing transport execution, when one exists. Its
  /// presence also marks the call as a transport sub-dispatch rather than a
  /// model-direct one.
  parent : ToolExecutionToken?
  /// Registry-assigned identity, shared with nested calls only as their opaque
  /// `parent` token.
  token : ToolExecutionToken
  /// Defer one context — typically a nested-dispatch context ferried by a
  /// composite tool, or a fresh plugin-sourced instruction — until this tool's
  /// final result reaches the agent loop.
  /// Source: `index.ts:410` `deferContext`.
  defer_context : (@llm.Message) -> Unit
  /// Mark a successful final result as terminal for the current agent turn.
  /// Source: `index.ts:419` `concludeTurn`.
  conclude_turn : () -> Unit
}

///|
/// A registered tool: its schema plus the execution function.
///
/// Source: `index.ts:216` `ToolDefinition`. `ToolDefinition extends
/// ToolSchema` in TS; MoonBit structs do not inherit, so the three
/// `ToolSchema` fields (`llm/types.mbt`) are repeated here. `execute` returns
/// the canonical value or raises — the port's synchronous stand-in for the TS
/// promise rejecting.
pub(all) struct ToolDefinition {
  name : String
  description : String
  /// JSON Schema object for the arguments.
  parameters : Json
  /// Whether the model may defer loading this tool's definition until a
  /// developer message names it. The TS option is `deferLoading?: true`, so
  /// `false` is its absence; `schema_of` preserves the flag through every
  /// schema projection, as `index.ts:1297` does.
  /// Source: `schema.ts:500` `DefineToolOptions.deferLoading`.
  defer_loading : Bool
  /// Mandatory canonical output declaration.
  output : ToolOutputDefinition
  /// Run one accepted call and return only its canonical lossless-JSON value.
  execute : (Json, ToolRunContext) -> Json raise Error
  /// Cooperative tool-call timeout budget in milliseconds. `None` is no
  /// deadline.
  timeout_ms : Int?
  /// Pure synchronous classifier for overlap with sibling tool calls. Only
  /// `true` opts in; absence is exclusive.
  is_concurrency_safe : ((Json) -> Bool)?
  /// How to present the PENDING state of one call in a UI, derived from the
  /// call's arguments. Pure and side-effect-free: a UI may call it during live
  /// streaming AND a session-log replay. Absent falls back to a generic
  /// presentation.
  /// Source: `index.ts:271` `presentCall`.
  present_call : ((Json) -> ToolCallView?)?
  /// How to present the COMPLETED state, given the same arguments and the
  /// durable result projection. Absent keeps the pending title and renders the
  /// raw result content.
  /// Source: `index.ts:283` `presentResult`.
  present_result : ((Json, ToolResult) -> ToolResultView?)?
  /// Synchronous last-mile transform for model-facing content. The registry
  /// snapshots this callback when execution starts and invokes it exactly once
  /// for every normalized outcome, including pipeline failures that bypass
  /// `tools/post-execute`, immediately before materialization. Returning `None`
  /// preserves the content. Absent when the tool declared none.
  /// Source: `index.ts:241` `finalizeContent`.
  finalize_content : ContentFinalizer?
  /// Execution-prepared content installed before `tools/post-execute` policies.
  /// The registry snapshots this callback when the call starts and runs it once
  /// for a normalized outcome entering post-execute; policy replacements remain
  /// authoritative, and a raise is contained as the call's final error, exactly
  /// as a throwing projector is at `index.ts:1648-1660`. Returning `None`
  /// preserves the renderer output. Absent when the tool declared none.
  /// Source: `index.ts:238` `projectContent` (added upstream in 0.2.1).
  project_content : ContentProjector?
}

///|
/// A tool-owned content transform applied immediately before the result is
/// materialized and published.
///
/// Source: `index.ts:241` `finalizeContent`. TS requires the callback to be
/// total and never throw, and the registry still contains a throw as one safe
/// final error (`:1647-1651`); the port declares `raise Error` so that
/// containment has a subject, which is what
/// `tools.spec.ts:203` exercises.
pub type ContentFinalizer = (ToolExecution, ToolExecutionResult) -> Array[
  @llm.ContentBlock,
]? raise Error

///|
/// A tool-owned content projection installed on the normalized outcome before
/// `tools/post-execute` policies run.
///
/// Source: `index.ts:238` `projectContent`. TS types the callback
/// `(exec, result) => ContentBlock[] | undefined` and the registry still
/// contains a raise as one safe final error (the `:1648-1660` try/catch), so
/// the port declares `raise Error` for the same reason `ContentFinalizer`
/// does. The snapshot semantics differ from the finalizer in one deliberate
/// way upstream pins at `tools.spec.ts`: the callback is captured when the
/// call starts, so a definition mutated mid-call cannot change which
/// projection runs, while post-execute replacements remain authoritative over
/// what it produced.
pub type ContentProjector = (ToolExecution, ToolExecutionResult) -> Array[
  @llm.ContentBlock,
]? raise Error
