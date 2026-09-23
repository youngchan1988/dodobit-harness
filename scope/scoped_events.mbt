// The declared scoped events, and what each payload can be checked against.
//
// Ported from deepseek-harness `packages/core/scope/src/scoped-events.generated.ts`
// (50 lines, generated there by `pnpm run gen-scoped-events`).
//
// Deviations from the TS source:
// - Each TS entry is a resolver that reads a field off an argument object
//   (`args[0]['agent']`, and `args[1]['scope']` for `system-prompt/assemble`).
//   A MoonBit event payload is typed by the domain that owns the bus, and the
//   ported `EventValue` carries no object, so a table cannot reach into a
//   payload. What survives is the part the generator actually encodes: which
//   events are scope-filtered at all, and whether the payload names a routing
//   subject the carrier must match or cannot expose one. Reading the field stays
//   with the host, which owns the payload type.
// - The record is an insertion-ordered `Map` rather than a frozen object, so
//   the emitted order is the order the generator wrote.
// - `Object.freeze` and the `Readonly<Record<...>>` type have no counterpart and
//   nothing here is written after construction.

///|
/// How a scope-filtered event's payload relates to its routing carrier.
/// Source: `scoped-events.generated.ts:8-38` — a resolver function means the
/// payload names a subject; a `null` resolver means the payload cannot expose
/// its routing key.
pub(all) enum ScopedSubject {
  /// The payload names the routing subject, so a carrier keyed to a different
  /// key than the arguments name is a dispatch bug.
  Subject
  /// The payload cannot expose its external routing key, so the invariant
  /// checks carrier presence only.
  Presence
} derive(Eq, Debug)

///|
/// Every declared scoped event, in the order the generator emitted it.
/// Source: `scoped-events.generated.ts:10-38` — the agent-, goal-, approval-,
/// system-prompt-, tools- and user-questions- families name a subject; the
/// session- and subagent- families are presence-only, because their payloads
/// carry no external key (see the plan's identity convention).
let scoped_subjects : Map[String, ScopedSubject] = Map([
  ("agent/assistant-stream", Subject),
  ("agent/created", Subject),
  ("agent/disposed", Subject),
  ("agent/error", Subject),
  ("agent/inbox/claimed", Subject),
  ("agent/inbox/discarded", Subject),
  ("agent/inbox/inserted", Subject),
  ("agent/pre-step", Subject),
  ("agent/request", Subject),
  ("agent/request-error", Subject),
  ("agent/status", Subject),
  ("agent/turn-stopping", Subject),
  ("approval/request", Subject),
  ("goal/changed", Subject),
  ("session/created", Presence),
  ("session/disposed", Presence),
  ("session/event", Presence),
  ("session/flush", Presence),
  ("subagent/end", Presence),
  ("subagent/start", Presence),
  ("system-prompt/assemble", Subject),
  ("tools/execute", Subject),
  ("tools/post-execute", Subject),
  ("tools/pre-execute", Subject),
  ("tools/ptc-dispatch-log", Subject),
  ("tools/result", Subject),
  ("user-questions/request", Subject),
])

///|
/// Resolve the declaration of one runtime event name.
/// Source: `scoped-events.generated.ts:48-50` `scopedSubjectResolverFor` —
/// `None` when the event is not scope-filtered.
pub fn scoped_subject_of(event : String) -> ScopedSubject? {
  scoped_subjects.get(event)
}
