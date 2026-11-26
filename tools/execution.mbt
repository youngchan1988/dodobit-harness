// The tool execution pipeline: argument materialization, the ordered
// pre-execute / guard gate, the around-dispatch `tools/execute` chain, the
// post-execute chain, definition-owned content finalization, and the
// `tools/result` notification.
//
// Ported from deepseek-harness `packages/core/tools/src/index.ts` — the
// execution half. The registry half (`:641-1332`) is `registry.mbt`. The
// functions below carry their TS source line: `execute` (`:1348`),
// `completeScheduledExecution` (`:1352`), `createExecution` (`:1370`),
// `prepareExecution` (`:1470`), `dispatchToolBody` (`:1541`),
// `dispatchScheduledExecution` (`:1578`), `finalizeScheduledExecution`
// (`:1618`), `finishScheduledExecution` (`:1640`), `applyFinalContent`
// (`:1658`), `notifyResult` (`:1666`), `serviceAsk` (`:1698`), `postExecute`
// (`:1751`), `markCanonical` (`:1796`), `createSuccessResult` (`:1802`),
// `normalizeDispatchResult` (`:1835`), `materializeFinalResult` (`:1856`),
// `createExecutionToken` (`:1875`), `toolErrorResult` (`:1879`), and the
// result / decision / approval vocabulary at `:470-599` and `:760-800`.
//
// # Deviations from the TS source, all deliberate
//
// **The 0.2.2 error contracts are ported; only their cancellation arm is
// not.** `ToolContextUnavailableError` (`contracts.ts:316`), the
// `ApprovalError` codes (`error-codes.ts`), guard denials carrying
// `ToolErrorInfo` (`contracts.ts:405-417`), and post-execute blocks carrying
// one (`contracts.ts:389`) all land here. What does NOT: the two commits that
// classify a thrown signal reason or `AbortError` as `ABORTED` /
// `ABORTED_BEFORE_DISPATCH` (`fc6afa97fe`, `9b4b278b3e`) — both read
// `state.callerSignal`, and `cancellationStates` does not exist without
// `AbortSignal`. `ApprovalErrorCode::Cancelled` therefore records an approval
// channel that reported `Cancelled`, which is the one cancellation fact the
// port's approval seam still carries; there is no caller-cancellation arm to
// merge into it.
//
// **Cancellation is deleted, not ported.** `AbortSignal`, `AbortController`,
// `fuseToolSignals` (`:1898-1925`), `isAborted` (`:1890`),
// `toolAbortedResult` (`:1928`), `toolAbortedBeforeDispatchResult` (`:1942`),
// `callerCancelled` (`:1519`), `cancellationResult` (`:1527`),
// `cancellationStates` (`:810` — `:812` is `contentFinalizers`, the
// neighbouring field), `ToolExecutionInput.signal`,
// `ApprovalRequest.signal` (`:1720`, the `signal: exec.signal` the approval
// request forwards), and the two canonical error codes `TOOL_ABORTED` /
// `TOOL_ABORTED_BEFORE_DISPATCH` (`:466`, `:469`) have no counterpart in a
// synchronous model. The consequence is that the four points where the TS
// pipeline re-checks cancellation — after `createExecution`, after the
// pre-execute gate, after the around-dispatch chain, and after post-execute —
// collapse into one straight-line path, and `PreToolDecision.cancel` has no
// result to select, so that arm is deleted too. Every affected spec case is
// enumerated below, not summarized.
//
// **The staged scheduler is collapsed into one call.** `ToolRuntimeScheduler`'s
// four methods (`prepare` / `dispatch` / `finalize` / `finish`, declared at
// `:450` / `:452` / `:454` / `:456` in the interface at `:448-457`; `:463` is
// the `TOOL_RUNTIME_SCHEDULER` symbol the interface is reached through) exist
// in TS so the agent loop's parallel scheduler can interleave the ordered
// policy stages around overlapping dispatches. Nothing schedules here, so the
// stages survive as the private functions below and `execute` composes them;
// the published `tool_runtime_scheduler` slot in `registry.mbt` still names
// the seam. `ScheduledToolPreparation` and `ScheduledToolDispatch` keep their
// three-arm and two-arm shapes so each stage boundary stays explicit.
//
// **`markCanonical` is a field, not a WeakMap.** TS keys a
// `WeakMap<object, ToolExecutionToken>` by RESULT OBJECT IDENTITY
// (`:1793` declares the table, `:1796` the marking method), which is what
// tells a delegated core result apart from a result some other dispatch
// minted. MoonBit has no object identity to test, so the
// mark rides the result as a private field. The semantics are identical: a
// result carries the token of the dispatch that normalized it, and
// `normalize_dispatch_result` re-derives anything whose token is not its own.
// The cost is that `ToolExecutionResult` can derive neither `Eq` nor `Debug`
// (the mark is not part of the value a consumer reads), so the port exposes
// accessors instead and tests assert field by field, which is what the TS
// `toEqual` assertions read anyway.
//
// **`ctx.logger.warn` is a warning sink.** `ctx.logger` has no port; the
// registry carries a settable sink whose default discards, exactly as
// `session` and `agent` already do. `notifyResult`'s containment contract —
// a failing observer never changes the outcome, and every other observer still
// runs — is unchanged; only the destination of the diagnostic differs.
//
// **`ctx.get('approval')` is a typed accessor plus a host resolver.**
// `ToolRuntime.approval_of` is the port of the opportunistic
// `this.ctx.get('approval')` read at `:1701`: it is consulted at each ask, so
// an unmount mid-session degrades on the next ask, and `None` degrades to a
// denial. The host supplies the narrowing because the port's context holds the
// host's own service value type — the same reason `prompt_of` exists.
//
// **Three failure classes are unconstructible, so their cases are deleted.**
// `ToolExecutionInput.arguments` is declared `Json`, `ToolOutputDefinition`'s
// `meta` is declared `Json`, and `render` / `presentation_meta` are total, so
// (a) "arguments must be losslessly JSON-serializable", (b) "value is not
// lossless JSON" / "value snapshot failed", and (c) "output.render returned
// non-lossless JSON" / a throwing projector cannot arise. What remains
// reachable of the output contract is the schema check, which is what
// `createSuccessResult` enforces.
//
// **0.2.1-rc.3 `tool_set` is a parameter, not an input field.** Upstream adds
// `ToolExecutionInput.toolSet` (`contracts.ts:189`, `9d0c97b9d2`) so every
// pipeline stage reads it off the execution. The port's input is constructed
// by many call sites and tests, so `execute` / `execution_mode` take an optional
// `tool_set` and the prepared execution's record carries it to the three
// re-resolution sites (dispatch, wrapper normalization, post-execute
// replacement). Semantics are upstream's: with a set, `view` decides; without
// one, a conditional registration is unavailable and the call takes the
// historical dispatch-stage `UNKNOWN_TOOL` path.
//
// **Cancelled admitted calls are not settled here.** Upstream's shared pipeline
// settles a step-cancelled, never-dispatched call through the cancellation
// channel and applies its `finalizeContent` (`47b6867566`). The port's
// cancellation channel is `agent-loop/tool_calls.mbt`'s synthetic
// abort-before-dispatch result, written without ever calling `execute`, so a
// finalizer cannot run there without duplicating `finishScheduledExecution`
// outside the pipeline. The activation cases that observe that settlement —
// `activation.spec.ts:93` and `:104` — are not expressible and are not faked.
//
// # Spec cases this stage deletes, enumerated
//
// The stage's delivery contract is that deleted cases are listed one by one
// rather than summarized, so the four groups follow. Line numbers are the
// `it(` lines in `packages/core/tools/tests/` at the revision this stage
// ports.
//
// **A. Cancellation, signal fusion, and async timing — 19 cases in
// `tools.spec.ts`.** Each drives `AbortController` (or `await`s a signal
// change) and asserts on a fused signal, an `ABORTED*` code, or the order two
// unsettled promises resolve in. A synchronous pipeline has no such state to
// observe, and the two codes have no port.
//
// - `:797` returns ABORTED_BEFORE_DISPATCH when caller cancellation overtakes approval
// - `:1110` skips dispatch when caller cancellation arrives while pre-execute awaits
// - `:1142` maps an explicit pre-execute cancellation to the canonical before-dispatch result
// - `:1168` preserves a pre-execute denial that settles after cancellation
// - `:1200` preserves an async pre-execute failure that settles after cancellation
// - `:1232` rechecks caller cancellation after an async around-dispatch wrapper delegates
// - `:1270` skips dispatch when an around wrapper supplies an already-aborted signal
// - `:1301` uses ABORTED_BEFORE_DISPATCH when cancellation overtakes a wrapper short-circuit
// - `:1345` replaces a late wrapper success with ABORTED and preserves deferred contexts
// - `:1382` replaces a late post-execute success with ABORTED and preserves contexts
// - `:1428` preserves an around-dispatch failure that settles after cancellation
// - `:1460` preserves a tool-owned failure after the body observes cancellation
// - `:1490` preserves a post-policy failure that settles after cancellation
// - `:1516` fuses caller cancellation back into a wrapper replacement for the running body
// - `:1560` restores the required caller signal after around dispatch
// - `:1585` waits for an uncooperative started body before returning ABORTED
// - `:1621` materializes a pre-aborted call and publishes one result without entering pipeline phases
// - `:1676` lets argument materialization failure win over a pre-aborted signal
// - `:1782` re-fuses the caller signal with an around-dispatch replacement for the body
//
// **B. Inputs and values a typed carrier cannot express — 9 cases (4 of them
// with two variants each) in `tools.spec.ts`.** Each needs a value the
// declared types exclude: a non-lossless `Json`, a getter that drifts or
// throws, a stand-in that violates a closed union, or an object whose
// mutation is observable.
//
// - `:136` normalizes a contract-violating non-cloneable result before final notification
// - `:162` finalizes errors discovered while snapshotting non-content result fields
// - `:266` classifies a throwing body snapshot as invalid tool output
// - `:288` contains a throwing output.render / output.presentationMeta projector as one failed call (2 variants)
// - `:316` contains a throwing output.render / output.presentationMeta snapshot as one failed call (2 variants)
// - `:465` contains a non-JSON post-execute failure projection as a safe final error
// - `:648` normalizes a hostile thrown value whose inspection and coercion both throw
// - `:856` turns a rogue outcome from a NON-conforming approval stand-in into an isError result
// - `:1739` freezes core dispatch outcomes before around and post listeners can observe them
//
// **C. `scoped.spec.ts` — 7 cases plus half of one.** The same two causes,
// reached through the argument snapshot instead of a result.
//
// - `:62` keeps final-result observers synchronous (a type-level assertion; the port makes it structural — the listener returns `Unit`)
// - `:440` normalizes non-cloneable arguments and still publishes one scoped final outcome (its scoped/global fan-out half is covered by `:677`)
// - `:506` reads a stateful parent accessor once
// - `:545` uses one input snapshot for the normalized error shell
// - `:590` normalizes a throwing arguments accessor
// - `:618` rejects cloneable non-JSON arguments (2 variants)
// - `:655` reads nested arguments once into the executed snapshot
// - `:677`'s synchronous half is covered (fan-out, `emit` mode, failure containment and reporting); the half that needs an async `tools/execute` listener plus a microtask flush is deleted
//
// **D. Out of this stage's range, and left where they belong.**
//
// - `tests/execution-signal-types.spec.ts:97` `requires an exact AbortSignal at
//   every readonly tool view` — the file's only case, a pure `expectTypeOf`
//   assertion that `signal` is `AbortSignal` on `ToolExecutionInput`,
//   `ToolExecution`, `ToolRunContext` and `ToolDispatchExecution`. All four
//   carriers lose `signal` under the cancellation deviation, so the whole
//   `describe` has no subject. Deleted, not deferred.
// - `tools.spec.ts:2066` `register() returns the EXACT effect disposer: a
//   composite yield nests the teardown in order` — no execution pipeline runs
//   in it: the probe is `ctx.tools.register`'s disposer placed through a Cordis
//   fiber `effect` generator, and the async part is fiber teardown order. That
//   is the registry / Cordis-effect surface, not this stage's. NOT covered by
//   this stage; stage 8's suite does not carry a counterpart either, so it is
//   currently uncovered by the chain — recorded here for a registry follow-up
//   rather than claimed by stage 9.
//
// **A throwing guard is unconstructible.** TS calls `guardReason(exec)` from
// inside `prepareExecution`'s `try` (`:1496`), so a guard that throws lands in
// the catch at `:1513-1515` as a `final-result` — a failure that SKIPS
// post-execute. The port's `ToolGuard` (`registry.mbt:297`) is
// `(ToolExecution) -> String?`, a total function with no error effect, so no
// registered guard can raise and that branch has no subject. A guard that
// wants to deny returns a reason; there is no failure channel to accidentally
// take.
//
// **Lazy getters cannot drift.** TS snapshots `ToolExecutionInput` field by
// field, so a getter that returns a different value on each read (or throws)
// is observed exactly once. MoonBit struct fields are plain values with no
// getter to read, so the drift cases are unconstructible; the port keeps the
// same observable rule — one materialized argument value shared by every
// stage — by construction.
//
// **The guard stage's ordering promise is honoured here.** `registry.mbt`'s
// `register_guard` documents that a guard runs AFTER the extensible
// `tools/pre-execute` waterfall, and that the port published `guard_reason` for
// this stage to call. `prepare_execution` is that host: the gate's verdict is
// computed first, and a guard is consulted only when the gate allowed — or
// asked and was granted — so no listener can be ordered ahead of a guard by
// prepending.
//
// **`tools/ptc-dispatch-log` is the one declared event this stage does not
// host.** Its only dispatcher is `createRunCodeTool` (`ptc.ts:289-763`), which
// drives `PtcRuntime.run`, `session.append`, `approveEscalation` and promise
// concurrency — none of which reduce to the synchronous model, and none of
// which appears in any stage of the DOD-10 plan. The `run_code` tool is itself
// a seam (`PtcDispatchSeam`), so a waterfall over its inner dispatches has no
// subject; the name stays declared in `registry.mbt` for whichever stage lands
// that bridge.
//
// **`Object.freeze` and `deepFreeze` are structural or already downgraded.**
// A MoonBit struct's fields cannot be reassigned through a binding, so the
// "frozen execution / frozen result" assertions are satisfied by the type
// system; the argument snapshot reuses stage 1's `snapshot_json_value`
// detached copy, which is that stage's declared stand-in for `deepFreeze`.
// `UserMessage` becomes `@llm.Message`: the port flattens the llm message
// hierarchy, exactly as `session` and `agent` already do.

///|
/// The `approval` service name the registry reaches through `ctx.get`.
/// Source: `index.ts:1701` — `this.ctx.get('approval')`.
pub let approval_service_name : String = "approval"

///|
/// One closed approval outcome.
/// Source: `user-approval/src/types.ts:47` `ApprovalOutcome`. Callers fail
/// closed on `Unavailable`.
pub(all) enum ApprovalOutcome {
  /// A one-shot grant.
  AllowedOnce
  /// An explicit refusal.
  Rejected
  /// The request was withdrawn.
  Cancelled
  /// No answerer claimed it.
  Unavailable
} derive(Eq, Debug)

///|
/// Error name the registry records when approval does not grant a call.
/// Source: `error-codes.ts:9` `APPROVAL_ERROR_NAME`. `ApprovalError` names a
/// denial, not a thrown class: no code path raises it.
pub const APPROVAL_ERROR_NAME : String = "ApprovalError"

///|
/// One approval code recorded under `APPROVAL_ERROR_NAME`.
/// Source: `error-codes.ts:21` `ApprovalErrorCode` — the closed union of the
/// three non-granting outcomes, which TS derives from the constants.
pub(all) enum ApprovalErrorCode {
  /// A call the user rejected (`APPROVAL_REJECTED`).
  Rejected
  /// An approval request cancelled without a caller cancellation
  /// (`APPROVAL_CANCELLED`).
  Cancelled
  /// A call that needs approval when no approval service, Agent, or channel can
  /// answer it (`APPROVAL_UNAVAILABLE`).
  Unavailable
}

///|
/// The wire code of one approval denial.
/// Source: `error-codes.ts:12-18` — the three string constants.
pub fn ApprovalErrorCode::code(self : ApprovalErrorCode) -> String {
  match self {
    Rejected => "APPROVAL_REJECTED"
    Cancelled => "APPROVAL_CANCELLED"
    Unavailable => "APPROVAL_UNAVAILABLE"
  }
}

///|
/// One approval denial with its routable identity: the model-facing reason and
/// the `ApprovalError` code recorded beside it.
/// Source: `pipeline.ts:713` `approvalDenial`.
pub fn approval_denial(
  reason : String,
  code : ApprovalErrorCode,
) -> PreToolDecision {
  Deny(
    reason,
    Some({ name: APPROVAL_ERROR_NAME, code: code.code(), reason: None, }),
  )
}

///|
/// One pending approval request.
/// Source: `index.ts:1714-1720` — the object handed to `approval.request`.
pub(all) struct ApprovalRequest {
  /// The agent the question is routed through.
  agent : @scope.ScopeKey
  /// The tool whose operation requires a decision.
  tool_name : String
  /// Exact tool call being decided.
  call_id : @llm.ToolCallId
  /// The asker's human-readable explanation, when the decision supplied one.
  reason : String?
  /// The localized prompt text shown to the user (upstream 0.2.1
  /// `displayReason`), separate from the audited `reason`.
  display_reason : LocalizedText?
}

///|
/// Build one approval request.
pub fn approval_request(
  agent~ : @scope.ScopeKey,
  tool_name~ : String,
  call_id~ : @llm.ToolCallId,
  reason? : String,
  display_reason? : LocalizedText,
) -> ApprovalRequest {
  { agent, tool_name, call_id, reason, display_reason, }
}

///|
/// The approval channel the registry asks through.
///
/// Source: `index.ts:1701` — the `ApprovalService` read off the context. Only
/// the one method the pipeline calls is declared: `index.ts:1714` calls
/// `approval.request(...)` and reads nothing else off the service.
pub(all) struct ApprovalService {
  /// Ask for one decision. A raise is contained by the pipeline as the call's
  /// final error, exactly as a rejecting `request` promise is (`:1497-1499`).
  request : (ApprovalRequest) -> ApprovalOutcome raise Error
}

///|
/// Build one approval channel over its `request` implementation.
pub fn approval_service(
  request : (ApprovalRequest) -> ApprovalOutcome raise Error,
) -> ApprovalService {
  { request, }
}

///|
/// Structured error metadata for a failed tool call.
/// Source: `index.ts:470` `ToolErrorInfo`.
pub(all) struct ToolErrorInfo {
  name : String
  code : String
  /// Optional raw user-facing detail; durable projections preserve it but
  /// model-facing content does not include it.
  reason : String?
} derive(Eq, Debug)

///|
/// Canonical failure detail.
/// Source: `index.ts:479` `ToolFailure`.
pub(all) struct ToolFailure {
  /// Human-readable failure message without the `Error: ` envelope.
  message : String
  /// Internal error class and code used by policy and durable diagnostics.
  info : ToolErrorInfo?
} derive(Eq, Debug)

///|
/// Thrown (internally) when the model requests a tool that is not registered.
///
/// Source: `index.ts:487` `ToolNotFoundError`, which extends `HarnessError`
/// with the `UNKNOWN_TOOL` code. MoonBit has no subclassing, so the port
/// carries the code as an accessor, following `JsonSchemaError` and
/// `CodeRunFailedError`. The TS class also sets `this.name`; the accessor is
/// what `errorInfo` reads.
pub(all) suberror ToolNotFoundError {
  /// The name the caller asked for, plus how the model reaches it instead when
  /// the name IS visible and only the presentation denies calling it directly.
  ToolNotFoundError(String, String?)
}

///|
/// Build one unknown-tool failure.
/// Source: `index.ts:499` `constructor`.
pub fn tool_not_found_error(
  tool_name : String,
  reachable_from? : String,
) -> ToolNotFoundError {
  ToolNotFoundError(tool_name, reachable_from)
}

///|
/// The failure's own name, which the TS class sets so a routed failure reads
/// as `ToolNotFoundError` rather than as its base class.
/// Source: `index.ts:510` `this.name = 'ToolNotFoundError'`.
pub fn ToolNotFoundError::name(_self : ToolNotFoundError) -> String {
  "ToolNotFoundError"
}

///|
/// Stable machine-routable code of one unknown-tool failure.
/// Source: `index.ts:508` `'UNKNOWN_TOOL'`.
pub fn ToolNotFoundError::code(_self : ToolNotFoundError) -> String {
  "UNKNOWN_TOOL"
}

///|
/// The rendered message of one unknown-tool failure.
/// Source: `index.ts:503-507` — the two template branches; the port spells
/// them out because the empty reachable-from clause is not a value TS holds.
pub fn ToolNotFoundError::message(self : ToolNotFoundError) -> String {
  match self {
    ToolNotFoundError(tool_name, None) => "unknown tool \"" + tool_name + "\""
    ToolNotFoundError(tool_name, Some(reachable_from)) =>
      "unknown tool \"" + tool_name + "\": " + reachable_from
  }
}

///|
/// Thrown by a tool body when its composition or call lacks context the tool
/// requires, such as a calling Agent, an injected service, or an open turn. The
/// failure is not an argument the model can correct; `message` names the
/// missing context.
///
/// Source: `contracts.ts:316-326` `ToolContextUnavailableError`. The TS class
/// extends `HarnessError` with `TOOL_CONTEXT_UNAVAILABLE`; MoonBit has no
/// subclassing, so the port carries the code as an accessor exactly as it does
/// for `ToolNotFoundError`.
pub(all) suberror ToolContextUnavailableError {
  /// The detail naming the tool and the missing context.
  ToolContextUnavailableError(String)
}

///|
/// Stable machine-routable code of one unavailable-context failure.
/// Source: `error-codes.ts:24` `TOOL_CONTEXT_UNAVAILABLE`.
pub const TOOL_CONTEXT_UNAVAILABLE : String = "TOOL_CONTEXT_UNAVAILABLE"

///|
/// Build one unavailable-context failure.
pub fn tool_context_unavailable_error(
  message : String,
) -> ToolContextUnavailableError {
  ToolContextUnavailableError(message)
}

///|
/// The failure's own name, which the TS class sets so a routed failure reads as
/// `ToolContextUnavailableError` rather than as its base class.
/// Source: `contracts.ts:323` `this.name = 'ToolContextUnavailableError'`.
pub fn ToolContextUnavailableError::name(
  _self : ToolContextUnavailableError,
) -> String {
  "ToolContextUnavailableError"
}

///|
/// Stable machine-routable code of one unavailable-context failure.
pub fn ToolContextUnavailableError::code(
  _self : ToolContextUnavailableError,
) -> String {
  TOOL_CONTEXT_UNAVAILABLE
}

///|
/// The rendered message of one unavailable-context failure.
pub fn ToolContextUnavailableError::message(
  self : ToolContextUnavailableError,
) -> String {
  match self {
    ToolContextUnavailableError(message) => message
  }
}

///|
/// Thrown when a tool body or post-policy value violates its declared output.
/// Source: `index.ts:517` `ToolOutputError`.
pub(all) suberror ToolOutputError {
  /// The tool whose output was rejected, plus the violations in validation
  /// order.
  ToolOutputError(String, Array[String])
}

///|
/// Build one invalid-output failure.
pub fn tool_output_error(
  tool_name : String,
  violations : Array[String],
) -> ToolOutputError {
  ToolOutputError(tool_name, violations)
}

///|
/// The failure's own name.
/// Source: `index.ts:524` `this.name = 'ToolOutputError'`.
pub fn ToolOutputError::name(_self : ToolOutputError) -> String {
  "ToolOutputError"
}

///|
/// Stable machine-routable code of one invalid-output failure.
/// Source: `index.ts:522` `'INVALID_TOOL_OUTPUT'`.
pub fn ToolOutputError::code(_self : ToolOutputError) -> String {
  "INVALID_TOOL_OUTPUT"
}

///|
/// The rendered message of one invalid-output failure.
/// Source: `index.ts:521` — `tool "${toolName}" returned invalid output: ...`.
pub fn ToolOutputError::message(self : ToolOutputError) -> String {
  match self {
    ToolOutputError(tool_name, violations) =>
      "tool \"" +
      tool_name +
      "\" returned invalid output: " +
      violations.join("; ")
  }
}

///|
/// The violations of one invalid-output failure, in validation order.
/// Source: `index.ts:520` `violations`.
pub fn ToolOutputError::violations(self : ToolOutputError) -> Array[String] {
  match self {
    ToolOutputError(_, violations) => violations
  }
}

///|
/// Successful canonical tool execution, including its model projection.
/// Source: `index.ts:544` `ToolExecutionSuccess`.
///
/// `value` is execution-local and deliberately omitted from durable events.
/// `canonical_for` is the port's `canonicalResults`-entry equivalent (see the
/// file header) and is private: it is pipeline bookkeeping, not part of the
/// outcome a consumer reads.
pub(all) struct ToolExecutionSuccess {
  priv canonical_for : ToolExecutionToken?
  /// Execution-local canonical value.
  value : Json
  /// Model-facing rendered content.
  content : Array[@llm.ContentBlock]
  /// Tool-private presentation payload, absent when the tool declared no
  /// projector or the call was nested under a composite transport.
  meta : Json?
  /// Contexts this call ferries to the loop's active batch, absent when it
  /// ferried none.
  additional_contexts : Array[@llm.Message]?
  /// Whether the agent loop stops after committing this result batch.
  concludes_turn : Bool
}

///|
/// Failed canonical tool execution; failures never carry a successful value.
/// Source: `index.ts:557` `ToolExecutionFailure`.
pub(all) struct ToolExecutionFailure {
  priv canonical_for : ToolExecutionToken?
  /// The canonical failure detail.
  error : ToolFailure
  /// Model-facing content, which on failure is the rendered error text.
  content : Array[@llm.ContentBlock]
  /// Absent when the failure carries no presentation payload.
  meta : Json?
  /// Absent when the call ferried no context.
  additional_contexts : Array[@llm.Message]?
}

///|
/// The discriminated, execution-local outcome of one tool call.
/// Source: `index.ts:567` `ToolExecutionResult`.
pub(all) enum ToolExecutionResult {
  Success(ToolExecutionSuccess)
  Failed(ToolExecutionFailure)
}

///|
/// Whether this outcome failed.
/// Source: `index.ts:546` / `:558` — the `isError` discriminant.
pub fn ToolExecutionResult::is_error(self : ToolExecutionResult) -> Bool {
  match self {
    Success(_) => false
    Failed(_) => true
  }
}

///|
/// The model-facing content of this outcome.
pub fn ToolExecutionResult::content(
  self : ToolExecutionResult,
) -> Array[@llm.ContentBlock] {
  match self {
    Success(success) => success.content
    Failed(failure) => failure.content
  }
}

///|
/// The canonical value, present only on a success.
/// Source: `index.ts:548` — `value` exists only on the success arm.
pub fn ToolExecutionResult::value(self : ToolExecutionResult) -> Json? {
  match self {
    Success(success) => Some(success.value)
    Failed(_) => None
  }
}

///|
/// The canonical failure detail, present only on a failure.
pub fn ToolExecutionResult::error(self : ToolExecutionResult) -> ToolFailure? {
  match self {
    Success(_) => None
    Failed(failure) => Some(failure.error)
  }
}

///|
/// The tool-private presentation payload, absent when there is none.
pub fn ToolExecutionResult::meta(self : ToolExecutionResult) -> Json? {
  match self {
    Success(success) => success.meta
    Failed(failure) => failure.meta
  }
}

///|
/// The contexts this call ferries to the loop, absent when it ferried none.
pub fn ToolExecutionResult::additional_contexts(
  self : ToolExecutionResult,
) -> Array[@llm.Message]? {
  match self {
    Success(success) => success.additional_contexts
    Failed(failure) => failure.additional_contexts
  }
}

///|
/// Whether the loop stops after committing this result batch. Always `false`
/// on a failure: `concludesTurn` is declared only on the success arm.
/// Source: `index.ts:551` / `:565`.
pub fn ToolExecutionResult::concludes_turn(self : ToolExecutionResult) -> Bool {
  match self {
    Success(success) => success.concludes_turn
    Failed(_) => false
  }
}

///|
/// Build one successful outcome.
///
/// This is the port's spelling of the object literal a `tools/execute` wrapper
/// authors in TS (`:1814`), which a `pub(all)` struct with a private canonical
/// mark cannot express as a spread. The registry still owns the canonical mark:
/// a wrapper-authored result is re-normalized through the owning output
/// contract before it is published.
pub fn tool_execution_success(
  value~ : Json,
  content~ : Array[@llm.ContentBlock],
  meta? : Json,
  additional_contexts? : Array[@llm.Message],
  concludes_turn? : Bool = false,
) -> ToolExecutionResult {
  Success({
    canonical_for: None,
    value,
    content,
    meta,
    additional_contexts,
    concludes_turn,
  })
}

///|
/// Build one failed outcome.
/// Source: `:1840` — the failure arm of a wrapper-authored result.
pub fn tool_execution_failure(
  error~ : ToolFailure,
  content~ : Array[@llm.ContentBlock],
  meta? : Json,
  additional_contexts? : Array[@llm.Message],
) -> ToolExecutionResult {
  Failed({ canonical_for: None, error, content, meta, additional_contexts, })
}

///|
/// Build one failure detail.
/// Source: `index.ts:644` / `:1879` — the `{ message, info? }` object.
pub fn tool_failure(message~ : String, info? : ToolErrorInfo) -> ToolFailure {
  { message, info, }
}

///|
/// Build one structured error identity.
pub fn tool_error_info(
  name~ : String,
  code~ : String,
  reason? : String,
) -> ToolErrorInfo {
  { name, code, reason, }
}

///|
/// The dispatch this result was normalized for, or `None` before it has been
/// marked.
fn ToolExecutionResult::canonical_for(
  self : ToolExecutionResult,
) -> ToolExecutionToken? {
  match self {
    Success(success) => success.canonical_for
    Failed(failure) => failure.canonical_for
  }
}

///|
/// The same outcome carrying `content` in place of its own.
pub fn ToolExecutionResult::with_content(
  self : ToolExecutionResult,
  content : Array[@llm.ContentBlock],
) -> ToolExecutionResult {
  match self {
    Success(success) => Success({ ..success, content, })
    Failed(failure) => Failed({ ..failure, content, })
  }
}

///|
/// The same outcome carrying `contexts` in place of its own. A wrapper that
/// wants to APPEND to the contexts it received reads them off
/// `additional_contexts` first.
pub fn ToolExecutionResult::with_contexts(
  self : ToolExecutionResult,
  contexts : Array[@llm.Message]?,
) -> ToolExecutionResult {
  match self {
    Success(success) => Success({ ..success, additional_contexts: contexts, })
    Failed(failure) => Failed({ ..failure, additional_contexts: contexts, })
  }
}

///|
/// The same outcome carrying `meta` in place of its own.
pub fn ToolExecutionResult::with_meta(
  self : ToolExecutionResult,
  meta : Json?,
) -> ToolExecutionResult {
  match self {
    Success(success) => Success({ ..success, meta, })
    Failed(failure) => Failed({ ..failure, meta, })
  }
}

///|
/// The same outcome marked as canonical for `token`.
/// Source: `index.ts:1793` `markCanonical`.
fn ToolExecutionResult::mark_canonical(
  self : ToolExecutionResult,
  token : ToolExecutionToken,
) -> ToolExecutionResult {
  match self {
    Success(success) => Success({ ..success, canonical_for: Some(token), })
    Failed(failure) => Failed({ ..failure, canonical_for: Some(token), })
  }
}

///|
/// Localized text for one user-facing prompt.
///
/// Source: `index.ts:607` `PreToolDecision`'s `ask` arm (added upstream in
/// 0.2.1): `displayReason?: { readonly en: string; readonly [locale: string]: string }`.
/// The TS index-signature record becomes an explicit required `en` plus a
/// locale map, which is the same "at least English" contract without
/// index signatures.
pub(all) struct LocalizedText {
  /// The English text, always present.
  en : String
  /// Translations by locale tag; `en` is not repeated here.
  locales : Map[String, String]
} derive(Eq, Debug)

///|
/// Build one localized text.
pub fn localized_text(
  en : String,
  locales? : Map[String, String],
) -> LocalizedText {
  match locales {
    Some(locales) => { en, locales, }
    None => { en, locales: Map([]), }
  }
}

///|
/// Pre-dispatch decision.
/// Source: `index.ts:589-607` `PreToolDecision`.
///
/// `cancel` is deleted with the cancellation model (see the file header): its
/// whole purpose is to select `toolAbortedBeforeDispatchResult`, which does not
/// exist here. The `ask` arm carries the 0.2.1 `displayReason`: `reason` is
/// the audited approval reason and `display_reason` the localized prompt text.
pub(all) enum PreToolDecision {
  /// Run the call.
  Allow
  /// Materialize the model-facing reason and optional structured error
  /// identity, and never dispatch.
  Deny(String, ToolErrorInfo?)
  /// Run only after an approval service returns `AllowedOnce`.
  Ask(String?, LocalizedText?)
} derive(Eq, Debug)

///|
/// A decision that runs the call.
pub fn pre_decision_allow() -> PreToolDecision {
  Allow
}

///|
/// A decision that denies the call with `reason`.
/// Source: `index.ts:590` — the `deny` arm; `info` is optional.
pub fn pre_decision_deny(
  reason : String,
  info? : ToolErrorInfo,
) -> PreToolDecision {
  Deny(reason, info)
}

///|
/// A decision that routes the call through the approval channel.
/// Source: `index.ts:592` — the `ask` arm; `display_reason` is the 0.2.1
/// localized prompt text forwarded to the approval request.
pub fn pre_decision_ask(
  reason? : String,
  display_reason? : LocalizedText,
) -> PreToolDecision {
  Ask(reason, display_reason)
}

///|
/// Post-dispatch decision: accept, replace one projection, attach context, or
/// block.
/// Source: `index.ts:597` `PostToolDecision`.
///
/// TS spells the accept arm as a union of "content only" and "value only" and
/// still checks at runtime that neither is supplied twice, because a
/// structural type cannot forbid a non-conforming stand-in from setting both
/// (`:1775`). Carrying both as independent `Option`s keeps that check
/// reachable, which is what `tools.spec.ts:401` exercises.
pub(all) enum PostToolDecision {
  /// Keep the call successful, optionally replacing its content or value.
  Accept(Array[@llm.ContentBlock]?, Json?, Array[@llm.Message]?)
  /// Turn the call into an `isError` whose content is the corrective feedback,
  /// with an optional structured error identity recorded beside it.
  Block(Array[@llm.ContentBlock], ToolErrorInfo?, Array[@llm.Message]?)
} derive(Eq, Debug)

///|
/// An accept decision that changes nothing.
pub fn post_decision_accept() -> PostToolDecision {
  Accept(None, None, None)
}

///|
/// An accept decision that replaces the model-facing content.
pub fn post_decision_accept_content(
  content : Array[@llm.ContentBlock],
  additional_contexts? : Array[@llm.Message],
) -> PostToolDecision {
  Accept(Some(content), None, additional_contexts)
}

///|
/// An accept decision that replaces the canonical value, reprojecting content
/// and metadata from it.
pub fn post_decision_accept_value(
  value : Json,
  additional_contexts? : Array[@llm.Message],
) -> PostToolDecision {
  Accept(None, Some(value), additional_contexts)
}

///|
/// A block decision carrying corrective feedback and an optional structured
/// error identity.
/// Source: `contracts.ts:389` — the `block` arm's optional `info` (added
/// upstream in 0.2.2).
pub fn post_decision_block(
  feedback : Array[@llm.ContentBlock],
  info? : ToolErrorInfo,
  additional_contexts? : Array[@llm.Message],
) -> PostToolDecision {
  Block(feedback, info, additional_contexts)
}

///|
/// Per-call pipeline state the registry owns, kept outside every view a
/// listener or tool body receives.
///
/// Source: `index.ts:765` `ToolCancellationState` and the three
/// `WeakMap<ToolRunContext, …>` tables at `:812-814` (`contentFinalizers`,
/// `deferredContexts`, `cancellationStates`). TS keys them by the live
/// execution OBJECT; the port carries one record per call and closes
/// `ToolRunContext.defer_context` / `conclude_turn` over it, which is the same
/// lifetime without an identity test. `bodyInvoked` / `callerSignal` are
/// dropped with the cancellation model.
priv struct ExecutionRecord {
  /// The content transform snapshotted when the call started.
  /// Source: `index.ts:812` `contentFinalizers`.
  finalizer : ContentFinalizer?
  /// The step admission this call was prepared under, so every later
  /// re-resolution of the owning definition reads the same set.
  /// Source: `contracts.ts:189` `ToolExecutionInput.toolSet`.
  tool_set : ResolvedToolSet?
  /// The execution-prepared content projection snapshotted when the call
  /// started and run once on the normalized outcome entering post-execute.
  /// Source: `index.ts:833` `contentProjectors` (added upstream in 0.2.1);
  /// TS keys the table only for non-collapsed calls, which the capture site
  /// in `create_execution` reproduces.
  projector : ContentProjector?
  /// Contexts deferred through `defer_context`.
  /// Source: `index.ts:813` `deferredContexts`.
  deferred_contexts : Array[@llm.Message]
  /// Whether the body called `conclude_turn`.
  /// Source: `index.ts:814` `concludingExecutions`.
  mut concludes_turn : Bool
}

///|
/// One registry-minted execution plus the pipeline state that runs with it.
priv struct PreparedExecution {
  execution : ToolExecution
  record : ExecutionRecord
}

///|
/// The dispatch stage's outcome.
/// Source: `index.ts:439-443` `ScheduledToolDispatch`. A `Post` still needs
/// post-execute; a `Final` already matches `execute` failure semantics.
priv enum DispatchOutcome {
  Post(ToolExecutionResult)
  Final(ToolExecutionResult)
}

///|
/// What stage follows the ordered pre-execute and guard gate.
/// Source: `index.ts:434-438` `ScheduledToolPreparation`.
priv enum Preparation {
  /// Run the around-dispatch and body stage.
  Dispatch(PreparedExecution)
  /// Still needs post-execute.
  Post(PreparedExecution, ToolExecutionResult)
  /// Already final; post-execute is bypassed.
  Final(PreparedExecution, ToolExecutionResult)
}

///|
/// The ordered `tools/pre-execute` gate: a listener sees the execution and
/// returns the verdict the next listener (or the caller's continuation)
/// receives.
/// Source: `index.ts:146`.
pub type PreExecuteWaterfall[V] = ToolWaterfall[
  V,
  ToolExecution,
  PreToolDecision,
]

///|
/// The around-dispatch `tools/execute` chain: a listener may run the body via
/// `next()` and return its own result, or short-circuit it.
/// Source: `index.ts:157`.
pub type ExecuteWaterfall[V] = ToolWaterfall[
  V,
  ToolRunContext,
  ToolExecutionResult,
]

///|
/// The ordered `tools/post-execute` chain: the payload pairs the execution with
/// the dispatched result it is deciding on.
/// Source: `index.ts:169`.
pub type PostExecuteWaterfall[V] = ToolWaterfall[
  V,
  (ToolExecution, ToolExecutionResult),
  PostToolDecision,
]

///|
/// One registered `tools/*` waterfall listener.
/// Source: `index.ts:146` / `:157` / `:169` — the listener signature, plus the
/// routing state the TS hook record keeps (`events.ts:120-123`): an owner to
/// filter on and whether it opted out of filtering.
priv struct WaterfallHook[V, A, B] {
  id : Int
  owner : @cordis.Context[V]
  global : Bool
  callback : (A, () -> B raise Error) -> B raise Error
}

///|
/// One scope-filtered waterfall: listeners composed around a final
/// continuation, in registration order.
///
/// The three tools waterfalls share one implementation because they differ
/// only in payload and verdict. `tools/post-execute` carries two arguments, so
/// its payload is the pair.
///
/// Source: `index.ts:625-628` / `:1484` / `:1587` / `:1752` — every
/// `this.ctx.waterfall(carrier, name, …)` call site, hosted here on the
/// package-owned typed-table pattern stage 4 established for
/// `system-prompt/assemble` (see the registry file header).
pub struct ToolWaterfall[V, A, B] {
  priv event : String
  priv hooks : Array[WaterfallHook[V, A, B]]
  priv mut next_id : Int
}

///|
/// Create one empty waterfall for `event`.
pub fn[V, A, B] ToolWaterfall::new(event : String) -> ToolWaterfall[V, A, B] {
  { event, hooks: [], next_id: 0, }
}

///|
/// Register a listener.
/// Source: `events.ts:288-302` — registration order is delivery order, the
/// disposer names its own registration, and `{ prepend: true }` puts the
/// listener ahead of every registration so far (`system-prompt`'s waterfall
/// takes the same two options).
pub fn[V, A, B] ToolWaterfall::on(
  self : ToolWaterfall[V, A, B],
  listener : (A, () -> B raise Error) -> B raise Error,
  owner : @cordis.Context[V],
  prepend? : Bool = false,
  global? : Bool = false,
) -> () -> Bool {
  let id = self.next_id
  self.next_id = id + 1
  let hook : WaterfallHook[V, A, B] = { id, owner, global, callback: listener, }
  if prepend {
    self.hooks.insert(0, hook)
  } else {
    self.hooks.push(hook)
  }
  fn() -> Bool {
    let mut found = -1
    for index, hook in self.hooks {
      if found < 0 && hook.id == id {
        found = index
      }
    }
    if found < 0 {
      false
    } else {
      let _ = self.hooks.remove(found)
      true
    }
  }
}

///|
/// Dispatch `payload` through the scope carrier, composing every admitted
/// listener around `fallback`.
///
/// Extracted so the three event names cannot drift apart in the shape of
/// their dispatch.
pub fn[V, A, B] ToolWaterfall::dispatch(
  self : ToolWaterfall[V, A, B],
  carrier : @scope.ScopeCarrier[V],
  payload : A,
  subject : @scope.ScopeKey?,
  fallback : () -> B raise Error,
) -> B raise Error {
  match
    @scope.check_scoped_dispatch(
      self.event,
      @scope.DispatchReceiver::of(Some(carrier)),
      subject,
    ) {
    Err(error) => raise Failure(scoped_dispatch_message(error))
    Ok(_) => ()
  }
  let hooks : Array[WaterfallHook[V, A, B]] = []
  for hook in self.hooks {
    if admits(carrier, hook.owner, hook.global) {
      hooks.push(hook)
    }
  }
  let mut index = 0
  // `cell` holds `chain` so the closure can pass itself as the listeners' next.
  let cell : Array[() -> B raise Error] = []
  let chain = fn() -> B raise Error {
    let current = index
    index = current + 1
    match hooks.get(current) {
      Some(hook) => (hook.callback)(payload, cell[0])
      None => fallback()
    }
  }
  cell.push(chain)
  chain()
}

///|
/// One registered `tools/result` observer.
/// Source: `index.ts:191` — the notification's `void` signature, extended so a
/// raising observer is contained rather than fatal, which is what
/// `index.ts:1676-1685` does out of the dispatch loop.
priv struct ResultHook[V] {
  id : Int
  owner : @cordis.Context[V]
  global : Bool
  callback : (ToolExecution, ToolExecutionResult) -> Unit raise Error
}

///|
/// The `tools/result` fan-out.
///
/// Source: `index.ts:1666-1685` `notifyResult`. Deliberately NOT a waterfall:
/// the event's declared mode is `emit`, its listeners return nothing, and
/// `scoped.spec.ts:677` pins that with `dispatchModes === ['emit']`. The port
/// makes the difference structural — the callback returns `Unit`, so a
/// listener has no verdict to return.
pub struct ResultBus[V] {
  priv event : String
  priv hooks : Array[ResultHook[V]]
  priv mut next_id : Int
}

///|
/// Create an empty result fan-out for `event`.
pub fn[V] ResultBus::new(event : String) -> ResultBus[V] {
  { event, hooks: [], next_id: 0, }
}

///|
/// Register an observer.
/// Source: `events.ts:288-302`.
pub fn[V] ResultBus::on(
  self : ResultBus[V],
  listener : (ToolExecution, ToolExecutionResult) -> Unit raise Error,
  owner : @cordis.Context[V],
  prepend? : Bool = false,
  global? : Bool = false,
) -> () -> Bool {
  let id = self.next_id
  self.next_id = id + 1
  let hook : ResultHook[V] = { id, owner, global, callback: listener, }
  if prepend {
    self.hooks.insert(0, hook)
  } else {
    self.hooks.push(hook)
  }
  fn() -> Bool {
    let mut found = -1
    for index, hook in self.hooks {
      if found < 0 && hook.id == id {
        found = index
      }
    }
    if found < 0 {
      false
    } else {
      let _ = self.hooks.remove(found)
      true
    }
  }
}

///|
/// Deliver one outcome to every admitted observer, reporting each failure to
/// `report` and continuing.
///
/// Source: `index.ts:1676-1685` — TS dispatches in `emit` mode, which yields
/// the callbacks, then calls each inside its own `try`/`catch`. The port keeps
/// the same containment: one failing observer changes neither the outcome nor
/// the delivery to the others.
pub fn[V] ResultBus::dispatch(
  self : ResultBus[V],
  carrier : @scope.ScopeCarrier[V],
  subject : @scope.ScopeKey?,
  exec : ToolExecution,
  result : ToolExecutionResult,
  report : (Error) -> Unit,
) -> Result[Unit, String] {
  match
    @scope.check_scoped_dispatch(
      self.event,
      @scope.DispatchReceiver::of(Some(carrier)),
      subject,
    ) {
    Err(error) => return Err(scoped_dispatch_message(error))
    Ok(_) => ()
  }
  for hook in self.hooks {
    if admits(carrier, hook.owner, hook.global) {
      (hook.callback)(exec, result) catch {
        error => report(error)
      }
    }
  }
  Ok(())
}

///|
/// Describe a rejected scoped dispatch. The same two texts
/// `system-prompt/waterfall.mbt` renders, for the same scope invariant.
/// Source: `packages/core/scope/src/invariant.ts:18-31`.
fn scoped_dispatch_message(error : @scope.ScopedDispatchError) -> String {
  match error {
    MissingCarrier(event) =>
      "\"" +
      event +
      "\" is a scope-filtered event but was dispatched without a scope carrier — " +
      "pass scopeTarget(base, subject) as the dispatch thisArg"
    SubjectMismatch(event) =>
      "\"" +
      event +
      "\" was dispatched with a scope carrier keyed to a DIFFERENT subject than its arguments name — " +
      "the carrier key and the event's subject must be the same object"
  }
}

///|
/// Whether a listener owned by `ctx` may observe a dispatch through `carrier`.
/// Source: `events.ts:165-175` — `global` hooks bypass the filter, and the
/// filter is the carrier's own admission predicate.
fn[V] admits(
  carrier : @scope.ScopeCarrier[V],
  hook_owner : @cordis.Context[V],
  hook_global : Bool,
) -> Bool {
  if hook_global {
    true
  } else {
    carrier.admits(hook_owner)
  }
}

///|
/// Best-effort human-readable message from an arbitrary raised value.
/// Source: `index.ts:610` `errorMessage`.
///
/// The TS function has a total fallback because a hostile thrown value can trap
/// `instanceof`, property access, or string coercion. A MoonBit `Error` is a
/// closed value with no trapping accessor, so the port carries the same mapping
/// without the guard, and the port's suberrors that extend `HarnessError` in TS
/// are matched explicitly because MoonBit has no subclassing.
fn execution_error_message(error : Error) -> String {
  match error {
    @llm.HarnessError(message, _, _) => message
    Failure(message) => message
    ToolNotFoundError(_, _) as raised => ToolNotFoundError::message(raised)
    ToolContextUnavailableError(_) as raised =>
      ToolContextUnavailableError::message(raised)
    ToolOutputError(_, _) as raised => ToolOutputError::message(raised)
    ToolArgsError(_) as raised => ToolArgsError::message(raised)
    JsonSchemaError(_) as raised => JsonSchemaError::message(raised)
    _ => error.to_string()
  }
}

///|
/// Structured `{ name, code }` for a raised value that carries one.
/// Source: `index.ts:644` `errorInfo` — `error instanceof HarnessError`, which
/// in TS also covers the suberrors that extend it. All six are matched here,
/// each with the code its own accessor answers (`ToolArgsError` records
/// `INVALID_ARGS`, the constant on `schema.ts:467`).
fn execution_error_info(error : Error) -> ToolErrorInfo? {
  match error {
    @llm.HarnessError(_, code, _) =>
      Some({ name: "HarnessError", code, reason: None, })
    ToolNotFoundError(_, _) =>
      Some({ name: "ToolNotFoundError", code: "UNKNOWN_TOOL", reason: None, })
    ToolContextUnavailableError(_) =>
      Some({
        name: "ToolContextUnavailableError",
        code: TOOL_CONTEXT_UNAVAILABLE,
        reason: None,
      })
    ToolOutputError(_, _) =>
      Some({
        name: "ToolOutputError",
        code: "INVALID_TOOL_OUTPUT",
        reason: None,
      })
    ToolArgsError(_) =>
      Some({ name: "ToolArgsError", code: "INVALID_ARGS", reason: None, })
    JsonSchemaError(_) =>
      Some({
        name: "JsonSchemaError",
        code: "UNSUPPORTED_SCHEMA",
        reason: None,
      })
    _ => None
  }
}

///|
/// Derive one failure message from policy feedback without changing its
/// rendered blocks.
/// Source: `index.ts:627` `failureMessageFromContent`.
fn failure_message_from_content(content : Array[@llm.ContentBlock]) -> String {
  let parts : Array[String] = []
  for block in content {
    match block {
      @llm.Text(text) => parts.push(text.text)
      other => parts.push("[" + content_block_kind(other) + " content]")
    }
  }
  let text = parts.join("\n")
  if text.length() > 0 {
    text
  } else {
    "tool result blocked by post-execute policy"
  }
}

///|
/// The wire spelling of one content block, for the feedback rendering above.
/// Source: `index.ts:629` — `block.type`, which is the block's discriminant.
fn content_block_kind(block : @llm.ContentBlock) -> String {
  match block {
    @llm.Text(_) => "text"
    @llm.Reasoning(_) => "reasoning"
    @llm.Image(_) => "image"
    @llm.File(_) => "file"
    @llm.ToolCall(_) => "tool-call"
    @llm.ToolAddition(_) => "tool-addition"
    @llm.ToolRemoval(_) => "tool-removal"
  }
}

///|
/// Snapshot one body or policy value into the canonical invalid-output failure
/// class.
/// Source: `index.ts:543` `snapshotToolValue`.
///
/// The `undefined` branch and the "snapshot failed" catch have no subject: the
/// value is already `Json`, whose detached copy always exists (see the file
/// header). What remains is the deep copy every stage of this pipeline shares.
fn snapshot_tool_value(value : Json) -> Json {
  match @util.snapshot_json_value(value) {
    Some(detached) => detached
    // Unreachable: a `Json` value has a lossless detached copy, which is what
    // `snapshot_json_value` is for. Kept total rather than aborting so the
    // pipeline has no panic path.
    None => value
  }
}

///|
/// Normalize one raised value into the canonical failure result.
/// Source: `index.ts:1879` `toolErrorResult`.
fn tool_error_result(error : Error) -> ToolExecutionResult {
  let info = execution_error_info(error)
  let message = execution_error_message(error)
  Failed({
    canonical_for: None,
    error: { message, info, },
    content: [@llm.Text({ text: "Error: " + message, })],
    meta: None,
    additional_contexts: None,
  })
}

///|
/// Materialize the authoritative commit outcome immediately before
/// `tools/result`.
/// Source: `index.ts:1856` `materializeFinalResult`.
///
/// `materializePresentation` (`:635`) snapshots the projection and freezes it.
/// In the port the content blocks are typed, `meta` is `Json`, and a struct
/// whose fields cannot be reassigned is read-only, so the same guarantee is
/// structural; what survives is the detached copy of `meta`, taken for the
/// same reason every other JSON value here is copied.
fn materialize_final_result(
  result : ToolExecutionResult,
) -> ToolExecutionResult {
  match result {
    Success(success) =>
      Success({
        ..success,
        meta: match success.meta {
          Some(meta) => Some(snapshot_tool_value(meta))
          None => None
        },
      })
    Failed(failure) =>
      Failed({
        ..failure,
        meta: match failure.meta {
          Some(meta) => Some(snapshot_tool_value(meta))
          None => None
        },
      })
  }
}

///|
/// The context the pipeline dispatches through: the registry's own routing
/// predicate, keyed to the subject the call names.
/// Source: `index.ts:1482` / `:1586` / `:1668` — `scopeTarget(this, exec.agent)`
/// at every dispatch site.
fn[V] ToolRuntime::carrier_for(
  self : ToolRuntime[V],
  subject : @scope.ScopeKey?,
) -> @scope.ScopeCarrier[V] {
  @scope.scope_target(Some(fn(ctx) { self.service.filter(ctx) }), subject)
}

///|
/// Register a `tools/pre-execute` gate.
/// Source: `index.ts:146` — `ctx.on('tools/pre-execute', listener)`, whose
/// owner is the context the registration runs through, which is the accessor
/// this handle was resolved from.
pub fn[V] ToolRuntime::register_pre_execute(
  self : ToolRuntime[V],
  listener : (ToolExecution, () -> PreToolDecision raise Error) -> PreToolDecision raise Error,
  prepend? : Bool = false,
  global? : Bool = false,
) -> () -> Bool {
  self.state.pre_execute.on(listener, self.accessor, prepend~, global~)
}

///|
/// Register an around-dispatch `tools/execute` listener.
/// Source: `index.ts:157`.
pub fn[V] ToolRuntime::register_execute(
  self : ToolRuntime[V],
  listener : (ToolRunContext, () -> ToolExecutionResult raise Error) -> ToolExecutionResult raise Error,
  prepend? : Bool = false,
  global? : Bool = false,
) -> () -> Bool {
  self.state.execute.on(listener, self.accessor, prepend~, global~)
}

///|
/// Register a `tools/post-execute` listener.
/// Source: `index.ts:169`.
pub fn[V] ToolRuntime::register_post_execute(
  self : ToolRuntime[V],
  listener : (
    (ToolExecution, ToolExecutionResult),
    () -> PostToolDecision raise Error,
  ) -> PostToolDecision raise Error,
  prepend? : Bool = false,
  global? : Bool = false,
) -> () -> Bool {
  self.state.post_execute.on(listener, self.accessor, prepend~, global~)
}

///|
/// Register a `tools/result` observer.
/// Source: `index.ts:191` — `ctx.on('tools/result', listener)`, an `emit`.
pub fn[V] ToolRuntime::register_result(
  self : ToolRuntime[V],
  listener : (ToolExecution, ToolExecutionResult) -> Unit raise Error,
  prepend? : Bool = false,
  global? : Bool = false,
) -> () -> Bool {
  self.state.results.on(listener, self.accessor, prepend~, global~)
}

///|
/// Route contained observer failures to a sink — the port's `ctx.logger.warn`
/// (`index.ts:1675`). The default discards them; a host that wants the
/// diagnostics installs one.
pub fn[V] ToolRuntime::set_warning_sink(
  self : ToolRuntime[V],
  sink : (String) -> Unit,
) -> Unit {
  self.state.warning_sink = sink
}

///|
/// Run one tool call through the whole pipeline.
///
/// Source: `index.ts:1348` `execute`, with `completeScheduledExecution`
/// (`:1354`) inlined as the stage switch. TS marks the entry `async` and the
/// port returns the materialized result directly (see the file header).
///
/// Cancellation arriving after entry would skip a not-yet-started body or
/// replace a successful outcome; with the synchronous model there is no entry
/// window for it to land in, so the call always runs to completion.
///
/// @param input - the typed same-process call input. The registry assigns its
///   correlation token before policy begins.
/// @returns the materialized final result.
pub fn[V] ToolRuntime::execute(
  self : ToolRuntime[V],
  input : ToolExecutionInput,
  tool_set? : ResolvedToolSet,
) -> ToolExecutionResult {
  let prepared = self.prepare_execution(input, tool_set?)
  match prepared {
    Final(step, result) => self.finish_scheduled_execution(step, result)
    Post(step, result) => {
      let projected = project_entering_post(step, result) catch {
        // A raising projector is contained as the call's final error and
        // post-execute never runs, exactly as `finalizeScheduledExecution`'s
        // catch does (`index.ts:1660-1662`).
        error =>
          return self.finish_scheduled_execution(step, tool_error_result(error))
      }
      self.finish_scheduled_execution(
        step,
        self.post_execute_stage(step, projected),
      )
    }
    Dispatch(step) =>
      match self.dispatch_scheduled_execution(step) {
        Final(result) => self.finish_scheduled_execution(step, result)
        Post(result) => {
          let projected = project_entering_post(step, result) catch {
            error =>
              return self.finish_scheduled_execution(
                step,
                tool_error_result(error),
              )
          }
          self.finish_scheduled_execution(
            step,
            self.post_execute_stage(step, projected),
          )
        }
      }
  }
}

///|
/// Install execution-prepared content on the normalized outcome before
/// post-execute policy begins.
///
/// Source: `index.ts:1648-1657` `finalizeScheduledExecution`'s projection
/// step (added upstream in 0.2.1): the snapshotted projector runs once for a
/// normalized outcome entering post-execute; returning `None` preserves the
/// renderer output, and a replacement is marked canonical for this dispatch.
/// Policy replacements remain authoritative — post-execute runs after this.
fn project_entering_post(
  step : PreparedExecution,
  result : ToolExecutionResult,
) -> ToolExecutionResult raise Error {
  match step.record.projector {
    None => result
    Some(project) =>
      match project(step.execution, result) {
        None => result
        Some(content) =>
          result.with_content(content).mark_canonical(step.execution.token)
      }
  }
}

///|
/// Materialize the input, mint the execution, and decide whether the call can
/// proceed.
/// Source: `index.ts:1370` `createExecution`.
///
/// A mode-collapsed call is denied BEFORE the extensible policy pipeline:
/// pre-execute listeners, approval, and guards must never observe — or worse,
/// approve — a call that can only fail. An unknown tool keeps the historical
/// dispatch-stage `UNKNOWN_TOOL` path so policy listeners still see every name
/// that reaches the registry.
fn[V] ToolRuntime::create_execution(
  self : ToolRuntime[V],
  input : ToolExecutionInput,
  tool_set? : ResolvedToolSet,
) -> Preparation {
  let token = self.mint_token()
  let call_id = input.call_id
  let root_call_id = match input.root_call_id {
    Some(root) => root
    None => call_id
  }
  let name = input.name
  let agent = input.agent
  let parent = input.parent
  let nested = parent is Some(_)
  let visible = self.get(name, scope?=agent, tool_set?)
  let collapsed = visible is Some(_) &&
    self.collapses(name, scope?=agent, nested)
  // The finalizer is captured BEFORE argument materialization, so a definition
  // that is unregistered or replaced mid-call cannot change which callback
  // this call runs. The collapse decides only whether the captured callback is
  // RETAINED: a collapsed call can never execute, so it drops the finalizer.
  let finalizer = if collapsed { None } else { visible_finalizer(visible) }
  // Same capture for the 0.2.1 content projector (`index.ts:1477-1479`):
  // snapshotted at call start, dropped when collapsed, run once on the
  // normalized outcome entering post-execute.
  let projector = if collapsed {
    None
  } else {
    match visible {
      Some(definition) => definition.project_content
      None => None
    }
  }
  // TS's `snapshotJsonValue(exec.arguments)` step and its
  // "must be losslessly JSON-serializable" failure have no subject here:
  // `input.arguments` is declared `Json`, so the detached copy always exists.
  let detached = snapshot_tool_value(input.arguments)
  let execution : ToolExecution = {
    call_id,
    root_call_id,
    name,
    schema: input.schema,
    arguments: detached,
    agent,
    parent,
    token,
  }
  let record : ExecutionRecord = {
    finalizer,
    projector,
    tool_set,
    deferred_contexts: [],
    concludes_turn: false,
  }
  let step : PreparedExecution = { execution, record, }
  if collapsed {
    // The name IS visible here, so the denial carries the route the model must
    // take instead. Without it the model reads a bare `unknown tool` for a tool
    // the prompt just declared and concludes the deployment is broken rather
    // than correcting itself.
    return Final(
      step,
      tool_error_result(
        ToolNotFoundError(
          name,
          Some(
            "only `" +
            RUN_CODE_NAME +
            "` is callable directly — call `" +
            name +
            "` from inside a `" +
            RUN_CODE_NAME +
            "` program instead",
          ),
        ),
      ),
    )
  }
  Dispatch(step)
}

///|
/// The content transform one visible definition declares, if any.
/// Source: `index.ts:1415` — `visible?.finalizeContent?.bind(visible)`.
fn visible_finalizer(visible : ToolDefinition?) -> ContentFinalizer? {
  match visible {
    Some(definition) => definition.finalize_content
    None => None
  }
}

///|
/// Run the ordered pre-execute and monotonic guard stages.
/// Source: `index.ts:1470` `prepareExecution`.
///
/// The four caller-cancellation checks TS interleaves here are dropped (see
/// the file header); what remains is the ordered gate itself.
fn[V] ToolRuntime::prepare_execution(
  self : ToolRuntime[V],
  input : ToolExecutionInput,
  tool_set? : ResolvedToolSet,
) -> Preparation {
  let created = self.create_execution(input, tool_set?)
  let step = match created {
    Dispatch(step) => step
    Post(_, _) => return created
    Final(_, _) => return created
  }
  let execution = step.execution
  try {
    let carrier = self.carrier_for(execution.agent)
    let gate = self.state.pre_execute.dispatch(
      carrier,
      execution,
      execution.agent,
      fn() { Allow },
    )
    let decision = match gate {
      Ask(reason, display_reason) =>
        self.service_ask(execution, reason, display_reason)
      Allow => Allow
      Deny(_, _) => gate
    }
    // `pipeline.ts:211-214`: an allow decision defers to the monotonic guards;
    // a deny decision is itself the denial. Both then read the same
    // `{ reason, info }` pair.
    let denial : ToolGuardDenial? = match decision {
      Allow => self.guard_reason(execution)
      Deny(reason, info) => Some({ reason, info, })
      // `service_ask` never returns `Ask`; it resolves the ask to allow or
      // deny. Kept total so the arm cannot be reached silently.
      Ask(_, _) =>
        Some({ reason: "approval could not be resolved", info: None, })
    }
    match denial {
      None => Dispatch(step)
      Some(denial) =>
        Post(
          step,
          materialize_final_result(
            Failed({
              canonical_for: None,
              content: [@llm.Text({ text: "Error: " + denial.reason, })],
              error: { message: denial.reason, info: denial.info, },
              meta: None,
              additional_contexts: None,
            }),
          ),
        )
    }
  } catch {
    error => Final(step, tool_error_result(error))
  }
}

///|
/// Resolve an `ask` decision to allow/deny through the approval seam.
///
/// Source: `index.ts:1698` `serviceAsk`. The seam is consumed opportunistically
/// with `ctx.get('approval')` — a deployment that composes no approval channel
/// keeps the historical degrade to deny, and an unmount mid-session degrades
/// the same way on the next ask. An agent-less execution also degrades: without
/// an agent there is no session to audit to and no UI to route to. Otherwise
/// the outcome maps one-to-one — `allowed-once` proceeds; the three non-grants
/// deny with distinct reasons so the model can tell a human "no" from an absent
/// approval channel. Every denial carries `ApprovalError` with
/// `APPROVAL_REJECTED`, `APPROVAL_CANCELLED`, or `APPROVAL_UNAVAILABLE`
/// (`pipeline.ts:449-492`).
fn[V] ToolRuntime::service_ask(
  self : ToolRuntime[V],
  exec : ToolExecution,
  reason : String?,
  display_reason : LocalizedText?,
) -> PreToolDecision raise Error {
  let approval = (self.approval_of)(self.accessor)
  let channel = match approval {
    Some(approval) => approval
    None =>
      return approval_denial(
        match reason {
          Some(reason) => reason
          None =>
            "tool \"" + exec.name + "\" requires approval (not yet supported)"
        },
        Unavailable,
      )
  }
  let agent = match exec.agent {
    Some(agent) => agent
    None =>
      return approval_denial(
        "tool \"" +
        exec.name +
        "\" requires approval, but the call has no agent to route it through",
        Unavailable,
      )
  }
  let outcome = (channel.request)({
    agent,
    tool_name: exec.name,
    call_id: exec.call_id,
    reason,
    display_reason,
  })
  match outcome {
    AllowedOnce => Allow
    Rejected =>
      approval_denial("the user rejected tool \"" + exec.name + "\"", Rejected)
    Cancelled =>
      approval_denial(
        "approval for tool \"" + exec.name + "\" was cancelled",
        Cancelled,
      )
    Unavailable =>
      approval_denial(
        "tool \"" +
        exec.name +
        "\" requires approval, but no approval channel is available",
        Unavailable,
      )
  }
}

///|
/// Run around-dispatch and the tool body.
///
/// Source: `index.ts:1583` `dispatchScheduledExecution`. Tool and unknown-tool
/// failures still receive post-execute; pipeline failures are already final.
/// The caller-cancellation replacement TS applies to a successful result on the
/// way out is dropped with the cancellation model.
fn[V] ToolRuntime::dispatch_scheduled_execution(
  self : ToolRuntime[V],
  step : PreparedExecution,
) -> DispatchOutcome {
  let execution = step.execution
  try {
    let carrier = self.carrier_for(execution.agent)
    let run_context = run_context_for(step)
    let result = self.state.execute.dispatch(
      carrier,
      run_context,
      execution.agent,
      fn() { self.dispatch_tool_body(step) },
    )
    let normalized = self.normalize_dispatch_result(step, result)
    let deferred = step.record.deferred_contexts
    let with_deferred = if deferred.length() == 0 {
      normalized
    } else {
      let merged : Array[@llm.Message] = []
      merged.append(deferred)
      match normalized.additional_contexts() {
        Some(contexts) => merged.append(contexts)
        None => ()
      }
      normalized.mark_canonical(execution.token).with_contexts(Some(merged))
    }
    Post(with_deferred)
  } catch {
    error => Final(tool_error_result(error))
  }
}

///|
/// The body-facing view of one prepared execution.
///
/// Source: `index.ts:401` `ToolRunContext`. The two callbacks write to the
/// call's own record, which is what makes a deferred context and a nested
/// conclusion reach this call's result rather than a shared one.
fn run_context_for(step : PreparedExecution) -> ToolRunContext {
  let execution = step.execution
  let record = step.record
  {
    call_id: execution.call_id,
    root_call_id: execution.root_call_id,
    name: execution.name,
    schema: execution.schema,
    arguments: execution.arguments,
    agent: execution.agent,
    parent: execution.parent,
    token: execution.token,
    defer_context: fn(context) { record.deferred_contexts.push(context) },
    conclude_turn: fn() { record.concludes_turn = true },
  }
}

///|
/// Dispatch the registered body.
///
/// Source: `index.ts:1541` `dispatchToolBody`. TS fuses the original caller
/// signal back into any around-wrapper replacement, because cancellation never
/// abandons a started body; with no signals to fuse, the body is simply
/// resolved and run.
fn[V] ToolRuntime::dispatch_tool_body(
  self : ToolRuntime[V],
  step : PreparedExecution,
) -> ToolExecutionResult {
  let execution = step.execution
  let nested = execution.parent is Some(_)
  let tool = match
    self.resolve_execution(
      execution.name,
      scope?=execution.agent,
      nested,
      tool_set?=step.record.tool_set,
    ) {
    Some(tool) => tool
    None => return tool_error_result(ToolNotFoundError(execution.name, None))
  }
  try {
    let returned = (tool.execute)(execution.arguments, run_context_for(step))
    create_success_result(step, tool, returned)
  } catch {
    error => tool_error_result(error)
  }
}

///|
/// Normalize an around-dispatch wrapper's authored result through the owning
/// output contract.
/// Source: `index.ts:1835` `normalizeDispatchResult`.
fn[V] ToolRuntime::normalize_dispatch_result(
  self : ToolRuntime[V],
  step : PreparedExecution,
  result : ToolExecutionResult,
) -> ToolExecutionResult raise Error {
  let execution = step.execution
  if result.canonical_for() == Some(execution.token) {
    return result
  }
  match result {
    Failed(failure) =>
      Failed({
        canonical_for: Some(execution.token),
        error: failure.error,
        content: failure.content,
        meta: failure.meta,
        additional_contexts: failure.additional_contexts,
      })
    Success(success) => {
      let nested = execution.parent is Some(_)
      let tool = match
        self.resolve_execution(
          execution.name,
          scope?=execution.agent,
          nested,
          tool_set?=step.record.tool_set,
        ) {
        Some(tool) => tool
        None =>
          return tool_error_result(ToolNotFoundError(execution.name, None))
      }
      let normalized = create_success_result(step, tool, success.value)
      match normalized {
        Success(rebuilt) =>
          Success({
            ..rebuilt,
            additional_contexts: success.additional_contexts,
          })
        Failed(_) => normalized
      }
    }
  }
}

///|
/// Snapshot, validate, render, and optionally project one successful body
/// value.
/// Source: `index.ts:1802` `createSuccessResult`.
fn create_success_result(
  step : PreparedExecution,
  tool : ToolDefinition,
  candidate : Json,
) -> ToolExecutionResult raise Error {
  let execution = step.execution
  let value = snapshot_tool_value(candidate)
  let violations = validate_json_schema_value(
    tool.output.schema,
    value,
    path="value",
  )
  if violations.length() > 0 {
    raise ToolOutputError(tool.name, violations)
  }
  let rendered = (tool.output.render)(execution.arguments, value)
  // `snapshotProjection` (`:529`) rejects a non-lossless projection and reports
  // a throwing projector as `output.<name> failed`. The port's projections are
  // total and return typed blocks, so only the detached copy survives — the
  // render output is copied so a later mutation of the tool's own array cannot
  // reach the published result.
  let content : Array[@llm.ContentBlock] = []
  content.append(rendered)
  let mut meta : Json? = None
  // Upstream 0.2.1 removed the top-level-only gate at `index.ts:1850`:
  // `presentationMeta` now projects for native and nested calls alike, so a
  // PTC sub-dispatch log entry carries the same replayable metadata a direct
  // call does (the `tool/ptc-dispatch` `meta` field, `types.ts:24`).
  match tool.output.presentation_meta {
    Some(project) =>
      meta = Some(snapshot_tool_value(project(execution.arguments, value)))
    None => ()
  }
  let concludes_turn = step.record.concludes_turn
  Success({
    canonical_for: Some(execution.token),
    value,
    content,
    meta,
    additional_contexts: None,
    concludes_turn,
  })
}

///|
/// Run the `tools/post-execute` chain over a dispatched result and apply its
/// decision.
/// Source: `index.ts:1751` `postExecute`.
///
/// `accept` keeps the call successful (replacing `content` or `value` when
/// given), `block` turns it into an `isError` whose content is the corrective
/// `feedback`. Either decision may attach contexts, ferried on the returned
/// result. Context deferred by the tool body survives an accepted result but is
/// discarded when the outer call is blocked; a block exposes only context the
/// blocking decision explicitly supplied.
fn[V] ToolRuntime::post_execute_stage(
  self : ToolRuntime[V],
  step : PreparedExecution,
  result : ToolExecutionResult,
) -> ToolExecutionResult {
  let execution = step.execution
  try {
    let carrier = self.carrier_for(execution.agent)
    let decision = self.state.post_execute.dispatch(
      carrier,
      (execution, result),
      execution.agent,
      fn() { post_decision_accept() },
    )
    match decision {
      Block(feedback, info, contexts) => {
        let message = failure_message_from_content(feedback)
        // TS omits the key entirely when the blocking decision supplied no
        // context (`:1763`), and the `accept` arm below collapses an empty
        // list the same way; passing `Some([])` through would be a third
        // encoding of "no contexts" that no consumer can tell apart.
        let contexts = match contexts {
          Some(entries) =>
            if entries.length() == 0 {
              None
            } else {
              Some(entries)
            }
          None => None
        }
        Failed({
          canonical_for: Some(execution.token),
          content: feedback,
          error: { message, info, },
          meta: None,
          additional_contexts: contexts,
        })
      }
      Accept(content, value, decision_contexts) => {
        if content is Some(_) && value is Some(_) {
          raise Failure(
            "tools/post-execute accept decision cannot replace both value and content",
          )
        }
        let additional_contexts : Array[@llm.Message] = []
        match result.additional_contexts() {
          Some(contexts) => additional_contexts.append(contexts)
          None => ()
        }
        match decision_contexts {
          Some(contexts) => additional_contexts.append(contexts)
          None => ()
        }
        let merged = if additional_contexts.length() > 0 {
          Some(additional_contexts)
        } else {
          None
        }
        match value {
          Some(value) => {
            if result.is_error() {
              raise Failure(
                "tools/post-execute cannot replace the value of a failed result",
              )
            }
            let nested = execution.parent is Some(_)
            let tool = match
              self.resolve_execution(
                execution.name,
                scope?=execution.agent,
                nested,
                tool_set?=step.record.tool_set,
              ) {
              Some(tool) => tool
              // The owning tool can be disposed by an earlier listener in this
              // same stage; re-resolution is what notices, and the raise is
              // contained by the catch below exactly as TS's throw is.
              None => raise ToolNotFoundError(execution.name, None)
            }
            let replaced = create_success_result(step, tool, value)
            replaced.mark_canonical(execution.token).with_contexts(merged)
          }
          None =>
            result
            .mark_canonical(execution.token)
            .with_content(
              match content {
                Some(content) => content
                None => result.content()
              },
            )
            .with_contexts(merged)
        }
      }
    }
  } catch {
    error => tool_error_result(error)
  }
}

///|
/// Apply the snapshotted tool-owned content transform without exposing other
/// result fields.
/// Source: `index.ts:1658` `applyFinalContent`.
///
/// A raising transform is contained: the call reports the raise as its final
/// error rather than losing the outcome, which is what `:1649-1651` does.
fn apply_final_content(
  record : ExecutionRecord,
  execution : ToolExecution,
  result : ToolExecutionResult,
) -> ToolExecutionResult raise Error {
  match record.finalizer {
    None => result
    Some(finalize) =>
      match finalize(execution, result) {
        None => result
        Some(content) => result.with_content(content)
      }
  }
}

///|
/// Materialize the candidate, apply definition-owned content finalization, then
/// materialize and notify the authoritative result.
/// Source: `index.ts:1634` `finishScheduledExecution`.
fn[V] ToolRuntime::finish_scheduled_execution(
  self : ToolRuntime[V],
  step : PreparedExecution,
  result : ToolExecutionResult,
) -> ToolExecutionResult {
  // TS materializes twice, each inside its own try: once on the candidate and
  // once on the finalized copy. `materializeFinalResult` is total in the port
  // (the only field whose losslessness TS checks is a `Json`, and the content
  // block array is typed), so the materialization try has no subject; the
  // content transform's try is the one that still contains a raise.
  let materialized = materialize_final_result(result)
  let final_result = materialize_final_result(
    apply_final_content(step.record, step.execution, materialized),
  ) catch {
    error => materialize_final_result(tool_error_result(error))
  }
  self.notify_result(step.execution, final_result)
  final_result
}

///|
/// Notify observers without exposing a mutation or error channel into the
/// outcome.
/// Source: `index.ts:1666` `notifyResult`.
///
/// TS freezes the live execution object before observers receive it; a struct
/// whose fields cannot be reassigned through a binding is already read-only, so
/// no equivalent step is needed.
fn[V] ToolRuntime::notify_result(
  self : ToolRuntime[V],
  execution : ToolExecution,
  result : ToolExecutionResult,
) -> Unit {
  let tool_name = execution.name
  let call_id = execution.call_id.value
  let report = fn(error) {
    (self.state.warning_sink)(
      "tool \"" +
      tool_name +
      "\" (" +
      call_id +
      "): tools/result observer failed: " +
      execution_error_message(error),
    )
  }
  let carrier = self.carrier_for(execution.agent)
  match
    self.state.results.dispatch(
      carrier,
      execution.agent,
      execution,
      result,
      report,
    ) {
    Ok(_) => ()
    // A rejected carrier is a dispatch bug rather than an observer failure, and
    // it reaches the same sink `check_scoped_dispatch` reports to elsewhere in
    // this package.
    Err(message) => (self.state.warning_sink)(message)
  }
}
