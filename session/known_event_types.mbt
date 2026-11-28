// The event vocabulary this build understands, and the event types whose
// model-visible effects need an explicit pure interpreter.
//
// Ported from deepseek-harness
// `packages/core/session/src/known-event-types.ts` (93 lines). That file is
// GENERATED there by `scripts/gen-persistence-catalog.ts` and verified fresh by
// `pnpm run verify-persistence-catalog`; the port keeps the emitted order and
// content verbatim, and regenerating it stays an upstream step.
//
// Deviations from the TS source:
// - TS builds two `ReadonlySet<string>` values. MoonBit's `Set` is not in the
//   prelude and the port has no ordering requirement, so the two sets are
//   ordered `Array[String]` literals with linear membership scans. At 62 and 1
//   entries the scan cost is not a concern, and the array preserves the
//   generator's emitted order, which the `Set` does not.
// - The public accessors hand out copies, so a caller cannot mutate the
//   vocabulary for the rest of the process the way it could with the module's
//   own array.

///|
/// Every `SessionEventMap` member declared in this repository — the event
/// vocabulary this build understands.
///
/// The persistence read path refuses to interpret a log containing a type
/// outside this set unless the event carries the envelope's `ignorable` marker
/// (see `SessionEvent.ignorable`): such a log was likely written by a newer
/// harness, and silently skipping a required event would reconstruct a wrong
/// session. Downstream (out-of-repo) plugin events are outside this list by
/// construction; the persisted `ignorable` marker is the compatibility
/// mechanism, and event-name registration was rejected because it does not
/// classify omission safety and would make reads composition-dependent.
///
/// Note that this list is deliberately WIDER than the types
/// `SessionEventData` models: `session/title`, `tool/ptc-dispatch`,
/// `approval/*`, `compaction/*` and the rest are declared by other packages in
/// this repository, so they arrive as `SessionEventData::Extension` yet still
/// count as known here — which is exactly what makes `surface.mbt` reject
/// surface metadata on them even when they are marked `ignorable`.
/// Source: `known-event-types.ts:22` `KNOWN_SESSION_EVENT_TYPES`.
let known_session_event_type_names : Array[String] = [
  "action-cards/decision", "agent-preset/selected", "agent/inbox/spliced", "approval/asked",
  "approval/decided", "approval/policy", "assistant/attempt", "assistant/message",
  "command/done", "command/run", "compaction/end", "compaction/prune", "compaction/start",
  "compaction/summary", "deliverables/presented", "developer/message", "feedback/message-delete",
  "feedback/message-put", "feedback/record", "goal/change", "hook/invoked", "hook/result",
  "image/offload", "job/registered", "job/settled", "llm/retry", "llm/retry-started",
  "model/selection", "permission/preset", "plan/mode", "request/context", "request/header",
  "sandbox/mode", "schedule/change", "session-log-deepseek/delivery-accepted", "session/end-seed",
  "session/title", "session/title-llm-request", "step/end", "step/start", "subagent/catalog",
  "subagent/descriptor", "subagent/model-selection-policy", "system/message", "team/member",
  "team/message/delivered", "team/message/queued", "team/mode", "team/task", "todo/write",
  "tool-workflow/agent-end", "tool-workflow/agent-start", "tool-workflow/run-end",
  "tool-workflow/run-start", "tool/call", "tool/ptc-dispatch", "tool/ptc-dispatch-start",
  "tool/result", "turn/end", "turn/start", "user/message", "web/deepseek-search-llm-request",
  "working-directory/change", "workspace-root/change", "workspace/changes",
]

///|
/// Event types whose model-visible effects require an explicit pure
/// interpreter.
/// Source: `known-event-types.ts:84` `MESSAGE_PROJECTION_EVENT_TYPES`.
let message_projection_type_names : Array[String] = ["image/offload"]

///|
/// Copy one vocabulary array so callers cannot mutate the module's own.
fn copy_types(types : Array[String]) -> Array[String] {
  let copy : Array[String] = []
  for name in types {
    copy.push(name)
  }
  copy
}

///|
/// The known session event vocabulary, in the generator's emitted order.
pub fn known_session_event_types() -> Array[String] {
  copy_types(known_session_event_type_names)
}

///|
/// Whether this build understands the event type at all, ignoring whether the
/// event is `ignorable`.
pub fn is_known_session_event_type(type_name : String) -> Bool {
  known_session_event_type_names.contains(type_name)
}

///|
/// The event types that must be interpreted by a supplied message projection.
pub fn message_projection_event_types() -> Array[String] {
  copy_types(message_projection_type_names)
}

///|
/// Whether the event type requires a message projection before it can be folded.
pub fn requires_message_projection(type_name : String) -> Bool {
  message_projection_type_names.contains(type_name)
}
