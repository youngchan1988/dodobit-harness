// Conversation call configuration, its adapter defaults, and field-wise
// equality.
//
// Ported from deepseek-harness `packages/llm/llm/src/call-config.ts` (78 lines).
//
// Provider routing, model, reasoning effort, and sampling values are
// request-header state that can affect cache reuse; request waterfalls replace
// them and the loop logs changed snapshots instead of allowing silent per-call
// drift.
//
// Deviation from the TS source: `markAgentLoopRequest` / `isAgentLoopRequest`
// are NOT ported. They key a process-local `WeakSet` on JavaScript request-object
// identity to tell loop-assembled requests from caller-assembled ones, and
// MoonBit has no weak references; the only callers belong to `dsh-agent-loop`,
// a later stage, which can carry the mark on the request it already owns.

///|
/// Provider, model, reasoning effort, and sampling scalars of one
/// conversation's requests.
///
/// Every field maps 1:1 onto the same-named `GenerateOptions` field; the loop
/// builds requests from the logged header rather than accepting these per call.
/// Source: `call-config.ts:23` `LlmCallConfig`.
pub(all) struct LlmCallConfig {
  provider : String
  model : String
  /// Absent is the TS field being omitted, which is not the same as an empty
  /// effort id.
  reasoning_effort : ReasoningEffortId?
  temperature : Double?
  max_tokens : Int?
  /// Stop sequences, compared element-wise in order.
  stop : Array[String]?
} derive(Eq, Debug)

///|
/// Effective config fields supplied by exact-model adapter resolution rather
/// than by the caller's request proposal.
///
/// Source: `call-config.ts:36` `LlmCallConfigAdapterDefaults`. TS types both
/// fields `true`, so an absent field is a field that is not `true`; `Bool`
/// carries those same two states without a second absent/`true` split.
pub(all) struct LlmCallConfigAdapterDefaults {
  reasoning_effort : Bool
  max_tokens : Bool
} derive(Eq, Debug)

///|
/// Field-wise equality over `LlmCallConfig` — the comparison a caller runs to
/// decide whether a proposed configuration is a real change (worth a logged
/// header snapshot) or the held one restated.
///
/// Source: `call-config.ts:49` `callConfigEquals`. The TS function is written
/// out by hand because `===` compares two `stop` arrays by reference; MoonBit's
/// derived `Eq` already compares them element-wise in order and every other
/// field by value, so the port delegates and keeps one definition of the
/// contract.
pub fn call_config_equals(a : LlmCallConfig, b : LlmCallConfig) -> Bool {
  a == b
}
