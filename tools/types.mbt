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
// the vocabulary its signatures are written in. Those declarations are staged
// in as the minimal carriers the DSL actually reads and forwards, and this
// stage declares only that much. The registry-owned members of the same TS
// types (`ToolExecution`'s token/parent/signal/agent, `ToolRunContext`'s
// `deferContext`/`concludeTurn`, the `ToolExecutionResult` envelope) are not
// declared here: they are the execution pipeline's, which stage 9 ports. The
// two presenters ARE declared here — stage 8 landed `presentation.mbt`, so
// `presentCall` / `presentResult` now have the view vocabulary they return, and
// they join `ToolDefinition` as optional closures beside every other tool
// callback. `finalizeContent` stays deferred to stage 9: its `ToolExecution` /
// `ToolExecutionResult` parameters are the execution pipeline's own. See
// `schema.mbt` for how `defineTool` wraps the two presenters.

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
  /// Pure replayable presentation projection, computed only for top-level
  /// calls. Absent when the tool declared none.
  presentation_meta : ((Json, Json) -> Json)?
}

///|
/// Runtime context handed to a tool implementation.
///
/// Source: `index.ts:401` `ToolRunContext`. The TS type extends the registry's
/// `ToolExecution` and adds `deferContext`/`concludeTurn`; both are registry
/// behaviour (the first ferries a nested-dispatch context back to the outer
/// result, the second marks a successful result terminal for the turn), so both
/// belong to the execution-pipeline stage. What the DSL itself needs — and
/// forwards untouched — is call identity, which is what this carrier declares
/// at the width stages 1–5 can already supply.
pub(all) struct ToolRunContext {
  /// The call being executed.
  call_id : @llm.ToolCallId
  /// Root model-requested call owning this execution tree.
  root_call_id : @llm.ToolCallId
  /// The dispatched tool name.
  name : String
} derive(Eq, Debug)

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
}
