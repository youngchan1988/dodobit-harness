// Conversation call configuration, its adapter defaults, and field-wise
// equality.
//
// Ported from deepseek-harness `packages/llm/llm/src/call-config.ts` (78 lines
// at baseline; the 0.2.1-rc.2 sync added `LlmCallControls` and `ConfigureCall`).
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
//
// 0.2.1-rc.2 sync notes:
// - `LlmCallControls` is its own struct; TS `LlmCallConfig extends
//   LlmCallControls` becomes repeated fields (`llm/types.mbt` header states
//   the same idiom).
// - `ConfigureCall` is ported as a bare function type; the `prepareCall`
//   application flow (deep-frozen detached inputs, compose once, widen back
//   to the captured route, then adapter defaults/validation) lives in the
//   not-ported `LlmRuntime` and belongs to the host seam. The reasoning /
//   cancellation acceptance cases in `tests/service.spec.ts` exercise that
//   runtime and are therefore not portable here.

///|
/// Concrete generation settings; omitted controls use the selected route's
/// defaults. Source: `call-config.ts` `LlmCallControls` (added by the
/// 0.2.1-rc.2 sync).
pub(all) struct LlmCallControls {
  /// Absent is the TS field being omitted, which is not the same as an empty
  /// effort id.
  reasoning_effort : ReasoningEffortId?
  temperature : Double?
  max_tokens : Int?
  /// Stop sequences, compared element-wise in order.
  stop : Array[String]?
} derive(Eq, Debug)

///|
/// Provider, model, reasoning effort, and sampling scalars of one
/// conversation's requests.
///
/// Every field maps 1:1 onto the same-named `GenerateOptions` field; the loop
/// builds requests from the logged header rather than accepting these per call.
/// Source: `call-config.ts:23` `LlmCallConfig`.
///
/// TS declares `extends LlmCallControls`; MoonBit structs do not inherit, so
/// the four control fields repeat here (sync-contract decision).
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
/// The control fields of one call config, detached from its route.
/// Source: `call-config.ts` `prepareCall`'s `controls` rest (`const { provider, model, ...controls } = config`).
pub fn LlmCallConfig::controls(self : LlmCallConfig) -> LlmCallControls {
  {
    reasoning_effort: self.reasoning_effort,
    temperature: self.temperature,
    max_tokens: self.max_tokens,
    stop: self.stop,
  }
}

///|
/// Synchronous, pure configuration of one call before defaults and validation.
/// Compose functions in the desired order; later writes replace earlier ones.
/// The returned controls cannot change the captured route: a configuration
/// that rewrites `provider`/`model` is widened back to the captured route by
/// the caller. Errors reject preparation before dispatch; only the resolved
/// configuration is recordable.
///
/// Modeled as a struct wrapping one closure. MoonBit has no named function
/// type alias in this toolchain, and the port's other callables are bare
/// closure *fields* of a larger struct (see `LlmSeam` in
/// `agent-loop/agent.mbt`); a named vocabulary item needs a named carrier,
/// so the closure rides a one-field struct and callers write
/// `(configure.apply)(controls, model)`.
///
/// Source: `call-config.ts` `ConfigureCall`. The port has no `LlmRuntime`
/// (the agent loop talks to a host-supplied `LlmSeam`), so the
/// `prepareCall(config, signal, configure?)` wiring that applies this —
/// freeze inputs, call once, widen the route, then adapter defaults and
/// validation — stays with the host; this type is the vocabulary a host
/// seam accepts. See the file header.
pub(all) struct ConfigureCall {
  /// Pure control selection over detached, deeply frozen proposed controls
  /// and captured model metadata; called once before defaults and validation.
  apply : (LlmCallControls, LlmResolvedModelInfo) -> LlmCallControls
}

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
