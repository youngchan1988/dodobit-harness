// The tool registry: scoped registration and resolution, the model
// presentation modes and the prompt contributions they generate, the
// fail-closed scheduling classifier, and the monotonic guard chain.
//
// Ported from deepseek-harness `packages/core/tools/src/index.ts` — the
// registry half (`:641-1332`), which is `ToolPresentationMode`, `Config`,
// `ToolRestriction` and its compiled form, the private `ToolView`, `ToolLayer`,
// the `ToolRuntime` service surface through `collapses`, and the event names
// `tools/change` / `tools/pre-execute` / `tools/execute` / `tools/post-execute`
// / `tools/ptc-dispatch-log`. The execution half (`:1333-1955`: `execute`,
// `prepareExecution`, `createExecution`, the dispatch bridge, the result
// envelope and finalization) is stage 9's.
//
// # Deviations from the TS source, all deliberate
//
// **The tools package owns its event plumbing, exactly as `system-prompt`
// does.** Stage 4 established the pattern for a waterfall whose listener
// returns a value the delivered `EventValue` enum cannot carry
// (`system-prompt/waterfall.mbt:10-40`), and DOD-15 requires this stage to use
// the same pattern rather than a second one. `tools/change` is an `emit` with
// no payload, so it needs no value channel, but it is still delivered by a
// package-owned `ToolChangeBus` — a listener table plus an ordered runner —
// instead of the ported `EventBus`, because the port's event bus lives behind
// `Context::get` and a package that owns a service does not also own the
// context's bus slot. `tools/pre-execute` / `tools/execute` /
// `tools/post-execute` are WATERFALLS whose payloads are `ToolExecution` /
// `ToolRunContext` / `ToolExecutionResult` — the execution pipeline's carriers.
// Their names are declared here so the registry half and the execution half
// share one home, and `execution.mbt` hosts all three on this same
// package-owned typed-table + `ScopeCarrier::admits` + `check_scoped_dispatch`
// pattern, with the tables living in `RuntimeState` so every view of the
// registry dispatches through the same registrations. Widening the accepted
// `EventValue` kernel is NOT the answer in either half.
//
// **The `tools/change` notification is explicit rather than a context
// dispatch.** `ScopedLayers` takes its notification as a callback
// (`scope/store.mbt:389`), so the registry hands it `changes.emit`. A listener
// that rejects with `Err` fails the registration that emitted it, which is the
// rollback a throwing TS listener performs out of `emit`.
//
// **`Async` is dropped.** `Config.maxParallelSubCalls` is resolved at the
// owning config boundary exactly as TS does, but nothing schedules: the value
// is carried for a future parallel scheduler. `ToolRuntimeScheduler`'s four
// methods take `ToolRunContext` and `ToolExecutionResult`, so the interface
// belongs to the execution half — and `execution.mbt` collapses it, because a
// synchronous model has no overlapping dispatches for the stages to interleave
// around. What this half publishes is the SEAM: the slot name
// `TOOL_RUNTIME_SCHEDULER` the scheduler is reached through.
//
// **The PTC runtime and the SDK renderers are seams, not implementations.**
// `peekRuntime` reads a `PtcRuntimeSeam` (stage 7's declared test seam) rather
// than a live `ctx.ptcRuntime` service, and the SDK renderer table is populated
// by registration. `ts-types.ts` (317 lines) and `py-types.ts` (818 lines) —
// the two modules that render the `tools:sdk` section — appear in NO stage of
// the DOD-10 plan and are NOT ported here; see the delivery note for that gap.
// Everything the registry does with a renderer is ported: the language is
// validated before any schema is projected, an unregistered language is
// rejected with the TS message, and the section body regenerates from the
// calling scope.
//
// **The reserved transport resolves at VIEW time, not at projection time.**
// TS's `run_code` definition carries its description and parameters as lazy
// getters (`ptc.ts:741`, `:752`), so `requirePtcTransport` itself never fails
// and the flavor-table rejection surfaces when `wireSchemas` reads them
// (`index.ts:1001`). A MoonBit definition holds plain values, so the port
// resolves when the view is built and carries the reason on the view
// (`ToolView.transport_failure`); `wire_schemas` reports it as the assembly's
// failure, which is the same observable outcome at the same boundary. The one
// difference is that `get` / `schemas` on such a scope read the transport as
// ABSENT rather than present-and-throwing-on-read.
//
// **`AbortSignal` / `AbortController` / `WeakMap` / `Object.freeze` have no
// counterpart.** `ToolExecutionInput.signal` is dropped (the synchronous model
// has no cancellation to carry), and `execution.mbt` replaces the three
// execution-pipeline `WeakMap` / `WeakSet` caches with one per-call record
// carried alongside the execution (see its file header). The read-only-ness of
// a pipeline execution view is structural in MoonBit — a struct's fields
// cannot be reassigned through a binding — so it needs no runtime check.
//
// **Visibility is per PACKAGE here, not per class.** TS keeps `view`,
// `schemaOf`, `modeFor`, `wireSchemas`, `sdkSchemas`, `collapses`,
// `resolveExecution`, `guardReason`, `requirePtcRuntime`, `requirePtcTransport`,
// `collapseSection`, `sdkSection` and `mintToken` private to `ToolRuntime`.
// A MoonBit `priv` member is visible to the whole package, so `execution.mbt` —
// a sibling module in this same package, which calls `guardReason`,
// `collapses`, `resolve_execution` and `mint_token` from the pipeline — could
// not reach a `priv` method any more than the whitebox suite could. Those methods are therefore `pub`, each
// carrying the source line it comes from; the honest description is "package
// API", not "published contract", and nothing outside the package has a reason
// to call them.
//
// **`guard` is named `register_guard`.** `guard` introduces a pattern guard in
// MoonBit and cannot be a function name. See the method's own note.
//
// **`register`'s two structural guards are deleted, not ported.**
// `index.ts:1046-1050` rejects a definition whose `output` is missing or whose
// `render` / `presentationMeta` are not functions. `ToolDefinition` declares
// all three as required fields of the declared types here, so no value of the
// type can reach `register` malformed and the guards have no subject. The
// reachable guards — the output JSON Schema, the timeout budget, the reserved
// name, the duplicate name — are all ported.
//
// **0.2.1-rc.2 sync.** `ToolPresentationMode` loses `Both` (upstream removed
// the `'both'` member, so the wire projection for every non-native mode is
// exactly the `run_code` transport); `schemaOf` preserves `deferLoading` on
// every projection; the SDK renderer seam takes the runtime's `programFormat`
// (a `function-body` SDK and a REPL SDK render different output
// instructions); and `createRunCodeTool` upstream gained a `ctx` parameter and
// a `resolveWorkingDirectory` bridge option — both dispatch-bridge facts that
// the port's `PtcDispatchSeam` documents rather than implements (see
// `ptc_schema.mbt`'s header and `ptc_calls.mbt`).
//
// **0.2.1-rc.3 sync — conditional tool admission per step (`9d0c97b9d2`).**
// `register` takes optional `ToolRegistrationOptions` (`when`), `resolve`
// evaluates each visible registration exactly once for a step, and the returned
// `ResolvedToolSet` governs declarations (`schemas` / `wire_schemas` /
// `sdk_schemas`), dispatch (`execute` / `execution_mode`), and nested calls for
// that step. A `false` condition removes the tool everywhere; a raised
// condition fails resolution with `ToolActivationError`
// (`TOOL_ACTIVATION_FAILED`), never as normal unavailability.
//
// Deviations from the TS source, all deliberate:
//
// - **The condition is synchronous and the context is narrower.** `when`
//   returns `Bool raise` rather than `boolean | Promise<boolean>`; step
//   preparation in the port has no async window. `ToolActivationContext.agent`
//   is the agent's `ScopeKey` — the port's agent identity for every scoped
//   registry operation — and `signal` is `@agent.CancelSignal`, the port's
//   cooperative cancellation flag.
// - **Registration identity is a minted integer.** TS compares object identity
//   (`current.registrations.get(name) === view.registrations.get(name)`); a
//   MoonBit struct value has no such identity test, so each `register` mints a
//   registry-unique id and `ResolvedToolSet.view` compares that. Removal and
//   same-name replacement exclude the old set's row exactly as identity
//   comparison does. The reserved transport carries no registration, so it is
//   admitted while the current view still presents one; a rebuilt transport
//   within the same step is not distinguished, which TS's identity check would
//   — no caller rebuilds the transport mid-step.
// - **The step's admission reaches prompt assembly through a provider thunk.**
//   TS module-augments `AssembleContext` with `toolSet`; a MoonBit struct cannot
//   be augmented from another package. `AssembleContext.tool_provider` carries
//   the already-filtered `ToolProviderResult`, and the provider registered in
//   `ToolRuntime::new` prefers it, so the resolved set — not a global "current
//   step" — decides the declared schemas.
// - **The executor plugin layer is not ported** (see `execution.mbt`), so the
//   post-admission fixes that live in it — accepted-batch settlement after
//   executor unload (`e9784c073b`), service-subject retention while calls settle
//   (`c0661b8408`), and keeping executor changes out of registry notifications
//   (`e727a3b161`) — have no subject here. There is one execution path and one
//   registry, so "the provider that accepted a batch is unloaded before it
//   settles" cannot arise.

// **0.2.3-alpha.2 sync — tool error contracts (`3f3e9caeae`, `7e180cfd70`,
// `3d8d0ba95c`, `3368b86e2c`, `09604ac04d`).** The registry half: a guard
// returns a `ToolGuardDenial` (reason plus optional `ToolErrorInfo`), not a bare
// reason, and `guard_reason` answers that record; `register_guard`'s contract
// and the monotonic first-denial-wins chain are unchanged. Planner
// (`pipeline.ts:211-214`) composes the denial with the pre-execute decision in
// `execution.mbt`, which now records the identity on the failed result.
// `ToolGuardDenial` is a struct rather than TS's `string | ToolGuardDenial`
// union because MoonBit has no structural union; `tool_guard_denial` is the one
// spelling and `None` remains abstain. The approval codes and
// `ToolContextUnavailableError` live in `execution.mbt`.

///|
/// The `tools` service name a context provides the registry under.
/// Source: `index.ts:789` — `super(ctx, 'tools')`.
pub let tools_service : String = "tools"

///|
/// The `tools/change` event name.
/// Source: `index.ts:201` (the `Events` declaration) and the emit site
/// `index.ts:815` (`() => { this.ctx.emit('tools/change') }`).
pub let change_event : String = "tools/change"

///|
/// The `tools/pre-execute` waterfall name.
/// Source: `index.ts:146`; hosted by stage 9 on this package's typed-table
/// pattern (see the file header).
pub let pre_execute_event : String = "tools/pre-execute"

///|
/// The `tools/execute` waterfall name.
/// Source: `index.ts:157`; hosted by stage 9 (see the file header).
pub let execute_event : String = "tools/execute"

///|
/// The `tools/post-execute` waterfall name.
/// Source: `index.ts:169`; hosted by stage 9 (see the file header).
pub let post_execute_event : String = "tools/post-execute"

///|
/// The `tools/ptc-dispatch-log` waterfall name.
/// Source: `index.ts:183`. Its only dispatcher is `createRunCodeTool`
/// (`ptc.ts:289-763`), which is not ported — the PTC dispatch half is a seam
/// (`PtcDispatchSeam`) and the SDK-section renderers are absent (see the file
/// header) — so the name is declared here without a host. See `execution.mbt`'s
/// deviation list.
pub let ptc_dispatch_log_event : String = "tools/ptc-dispatch-log"

///|
/// The `tools/result` notification name.
/// Source: `index.ts:191`; dispatched by `execution.mbt` on this package's own
/// scope-filtered fan-out.
pub let result_event : String = "tools/result"

///|
/// The scheduler seam of the internal staged view `dsh-agent-loop` consumes.
///
/// TS declares this as a `unique symbol` used as a computed property key on
/// `ToolRuntime` (`index.ts:463`), and its value is a `ToolRuntimeScheduler`:
/// `prepare` / `dispatch` / `finalize` / `finish`, all four typed in
/// `ToolRunContext` and `ToolExecutionResult`. Those two carriers are the
/// execution pipeline's, so the interface is stage 9's; the port publishes the
/// slot the scheduler is reached through, which is what a consumer imports.
/// Source: `index.ts:448-463`.
pub let tool_runtime_scheduler : String = "@deepseek-ai/dsh-tools.scheduler"

///|
/// How the registry presents its tools to the model.
/// Source: `index.ts:672` `ToolPresentationMode`. Upstream 0.2.1 removed the
/// `'both'` member: `ptc` now sends only `run_code` plus the generated SDK
/// prompt and the executor collapses to the same surface, and `native` sends
/// every visible schema. The port drops the `Both` variant with it; the TS
/// config schema's rejection of `'both'` is enforced by this closed enum.
pub(all) enum ToolPresentationMode {
  /// Every visible schema is sent (the default).
  Native
  /// Only `run_code` plus a generated SDK prompt; the executor collapses to the
  /// same surface.
  Ptc
} derive(Eq, Debug)

///|
/// The mode's config spelling.
/// Source: `index.ts:672` — the string-literal union members.
pub fn ToolPresentationMode::name(self : ToolPresentationMode) -> String {
  match self {
    Native => "native"
    Ptc => "ptc"
  }
}

///|
/// Plugin config: how the registered tools are presented to the model.
/// Source: `index.ts:656-676` `Config`. The schemastery schema's two defaults
/// are `ToolConfig::new`'s: `mode` defaults to `native` and
/// `maxParallelSubCalls` to 10, each already validated.
pub(all) struct ToolConfig {
  /// Model presentation.
  mode : ToolPresentationMode
  /// Concurrency cap for a `run_code` program's overlapping sub-calls.
  max_parallel_sub_calls : Int
}

///|
/// The default config: `native`, ten overlapping sub-calls.
/// Source: `index.ts:664-671` — `z.union([...]).default('native')` and
/// `z.natural().min(1).default(10)`.
pub fn ToolConfig::new() -> ToolConfig {
  { mode: Native, max_parallel_sub_calls: 10, }
}

///|
/// Resolve the `run_code` overlap cap at the owning config boundary, so a
/// direct (non-Loader) construction is checked too.
/// Source: `index.ts:775-781`.
pub fn resolve_max_parallel_sub_calls(value : Int?) -> Result[Int, String] {
  let max_parallel_sub_calls = match value {
    Some(value) => value
    None => 10
  }
  // `Number.isInteger` has no counterpart to check: `Int` is integral by type.
  if max_parallel_sub_calls < 1 {
    Err("maxParallelSubCalls must be a positive integer")
  } else {
    Ok(max_parallel_sub_calls)
  }
}

///|
/// Per-scope filter over the tools a scope inherits. Restrictions intersect and
/// do not affect scoped registrations or the reserved PTC mode transport.
/// Source: `index.ts:682-687` `ToolRestriction`.
pub(all) struct ToolRestriction {
  /// Global tool names that stay visible; everything else is removed.
  allow : Array[String]?
  /// Global tool names removed from visibility.
  deny : Array[String]?
}

///|
/// Build one filter. `allow` and `deny` are both optional, and a filter with
/// neither is rejected at registration rather than accepted as a no-op.
/// Source: `index.ts:682-687`.
pub fn ToolRestriction::new(
  allow? : Array[String],
  deny? : Array[String],
) -> ToolRestriction {
  { allow, deny, }
}

///|
/// One restriction compiled at registration for repeated live-global lookup.
/// Source: `index.ts:689-693` `CompiledToolRestriction`.
///
/// TS copies the readonly arrays into `Set`s at registration, so a caller that
/// mutates the array it passed cannot change a live filter. The port copies the
/// arrays themselves: a MoonBit `Array` is the same mutable container, and
/// membership by `contains` over a snapshot is what the `Set` bought.
priv struct CompiledToolRestriction {
  allow : Array[String]?
  deny : Array[String]?
}

///|
/// Compile one filter by snapshotting both name lists.
/// Source: `index.ts:1095-1098`.
fn compile_restriction(
  allow : Array[String]?,
  deny : Array[String]?,
) -> CompiledToolRestriction {
  {
    allow: match allow {
      Some(allow) => Some(allow.copy())
      None => None
    },
    deny: match deny {
      Some(deny) => Some(deny.copy())
      None => None
    },
  }
}

///|
/// Whether this compiled filter admits a global tool name.
/// Source: `index.ts:740-746` `admits` — an allow-list must name the tool, and
/// a deny-list must not.
fn CompiledToolRestriction::admits(
  self : CompiledToolRestriction,
  name : String,
) -> Bool {
  match self.allow {
    Some(allow) => if !allow.contains(name) { return false }
    None => ()
  }
  match self.deny {
    Some(deny) => if deny.contains(name) { return false }
    None => ()
  }
  true
}

///|
/// A guard denial: the model-facing reason and optional structured error
/// identity recorded on the failed result. Upstream also lets a guard return a
/// bare string; MoonBit has no structural union, so `reason` + `info` is the
/// one spelling and `None` is still the abstain arm.
/// Source: `contracts.ts:411-417` `ToolGuardDenial` (added upstream in 0.2.2).
pub(all) struct ToolGuardDenial {
  /// Model-facing reason rendered as the failed call's content.
  reason : String
  /// Structured error identity persisted beside the reason.
  info : ToolErrorInfo?
} derive(Eq, Debug)

///|
/// Build one guard denial.
pub fn tool_guard_denial(
  reason : String,
  info? : ToolErrorInfo,
) -> ToolGuardDenial {
  { reason, info, }
}

///|
/// A monotonic execution guard evaluated after every `tools/pre-execute`
/// listener and before the tool body. Returning a denial rejects the call;
/// returning `None` leaves it unchanged. Because guards have no allow result,
/// listener ordering cannot turn a denial back into permission.
/// Source: `index.ts:713` `ToolGuard`.
pub type ToolGuard = (ToolExecution) -> ToolGuardDenial?

///|
/// Opaque call identity that permits correlation without exposing mutable
/// execution state.
/// Source: `index.ts:302` `ToolExecutionToken`.
///
/// TS mints it with `Symbol()` and relies on symbol reference identity, which
/// MoonBit has no primitive for. The port brands an explicit string instead, so
/// two tokens are equal exactly when their strings are; the registry's minting
/// site (stage 9's `createExecution`) is what keeps them distinct, exactly as
/// calling `Symbol()` did.
pub(all) enum ToolExecutionTokenTag {
  ToolExecutionTokenTag
} derive(Eq, Debug)

///|
/// A branded execution token.
pub type ToolExecutionToken = @util.Branded[ToolExecutionTokenTag]

///|
/// Mint one execution token from its opaque identity string.
pub fn tool_execution_token(raw : String) -> ToolExecutionToken {
  @util.brand_string(raw, ToolExecutionTokenTag)
}

///|
/// Inputs for a tool's step-time activation condition.
/// Source: `contracts.ts:105-113` `ToolActivationContext` (upstream
/// `9d0c97b9d2`).
///
/// The TS `agent: Agent` is the port's `@scope.ScopeKey`: every registry
/// operation keys the agent by the scope it is mounted under
/// (`agent-loop/tool_calls.mbt`'s `agent_scope_key`), and a resolved set
/// compares that identity to keep admission agent-specific. `signal` narrows
/// to `@agent.CancelSignal`, the port's cooperative cancellation flag; there is
/// no async condition for it to interrupt (see `execution.mbt`'s file header).
pub(all) struct ToolActivationContext {
  /// Agent preparing the step.
  agent : @scope.ScopeKey
  /// Provider, model, and optional reasoning effort captured for the step.
  model_selection : @agent.ModelSelection
  /// Cancellation of step preparation.
  signal : @agent.CancelSignal
}

///|
/// Build one activation context.
/// Source: `contracts.ts:105-113`.
pub fn tool_activation_context(
  agent~ : @scope.ScopeKey,
  model_selection~ : @agent.ModelSelection,
  signal~ : @agent.CancelSignal,
) -> ToolActivationContext {
  { agent, model_selection, signal, }
}

///|
/// A tool's step-time availability condition. Upstream allows a Promise; the
/// port is synchronous, so the condition returns its answer directly and a
/// failure is raised rather than rejected.
/// Source: `contracts.ts:115-124` `ToolRegistrationOptions.when`.
pub type ToolActivationCondition = (ToolActivationContext) -> Bool raise

///|
/// Lifecycle-owned conditions for a registered tool.
/// Source: `contracts.ts:115-124` `ToolRegistrationOptions`.
pub(all) struct ToolRegistrationOptions {
  /// Decide whether the step's requests may call the tool. Omission enables it.
  when : ToolActivationCondition?
}

///|
/// Build one registration option set.
/// Source: `contracts.ts:115-124`.
pub fn ToolRegistrationOptions::new(
  when? : ToolActivationCondition,
) -> ToolRegistrationOptions {
  { when, }
}

///|
/// Failure to determine a tool's step-time availability: a condition raised
/// rather than answering. It is never normal unavailability, so it ends step
/// preparation instead of removing the tool.
/// Source: `contracts.ts:138-149` `ToolActivationError`.
pub(all) suberror ToolActivationError {
  /// `(tool name, condition failure message)`.
  ToolActivationError(String, String)
}

///|
/// Build one activation failure.
/// Source: `contracts.ts:145` `constructor`.
pub fn tool_activation_error(
  tool_name : String,
  cause : String,
) -> ToolActivationError {
  ToolActivationError(tool_name, cause)
}

///|
/// The tool whose condition failed.
pub fn ToolActivationError::tool_name(self : ToolActivationError) -> String {
  match self {
    ToolActivationError(tool_name, _) => tool_name
  }
}

///|
/// The underlying condition failure, rendered.
pub fn ToolActivationError::cause(self : ToolActivationError) -> String {
  match self {
    ToolActivationError(_, cause) => cause
  }
}

///|
/// The rendered message, exactly the TS constructor's text; the cause rides
/// beside it rather than inside it.
/// Source: `contracts.ts:145` — `cannot resolve availability of tool "<name>"`.
pub fn ToolActivationError::message(self : ToolActivationError) -> String {
  "cannot resolve availability of tool \"" + self.tool_name() + "\""
}

///|
/// Stable machine-routable code; the turn-end error code.
/// Source: `contracts.ts:146` `TOOL_ACTIVATION_FAILED`.
pub fn ToolActivationError::code(_self : ToolActivationError) -> String {
  "TOOL_ACTIVATION_FAILED"
}

///|
/// The failure's own name.
/// Source: `contracts.ts:147` `this.name = 'ToolActivationError'`.
pub fn ToolActivationError::name(_self : ToolActivationError) -> String {
  "ToolActivationError"
}

///|
/// One registered tool: its definition, its optional step condition, and the
/// identity a resolved set compares against later views.
/// Source: `contracts.ts:151-154` `ToolRegistration`.
priv struct ToolRegistration {
  definition : ToolDefinition
  when : ToolActivationCondition?
  /// Minted once per `register`, never reused: a resolved set compares this to
  /// tell the same registration from a same-name replacement.
  id : Int
}

///|
/// Caller-supplied description of one tool call. `execute` adds the
/// registry-owned token to form a pipeline `ToolExecution`; callers do not
/// choose that token.
/// Source: `index.ts:309-335` `ToolExecutionInput`.
///
/// `signal: AbortSignal` is dropped: the synchronous model has no cancellation
/// to carry (see the file header).
pub(all) struct ToolExecutionInput {
  call_id : @llm.ToolCallId
  /// Root model-requested call owning this execution tree. Callers omit it for
  /// a root execution; nested dispatchers propagate the enclosing value.
  root_call_id : @llm.ToolCallId?
  name : String
  /// Binding-time tool schema for a PTC inner call; never logged.
  schema : @llm.ToolSchema?
  /// Losslessly JSON-serializable parsed arguments (tools validate their own
  /// schema).
  arguments : Json
  /// The agent on whose behalf the call runs (set by the agent loop).
  agent : @scope.ScopeKey?
  /// Opaque token of the enclosing transport execution, when one exists. The
  /// token also marks the call as a transport sub-dispatch rather than a
  /// model-direct call: under `mode: 'ptc'`, only calls WITH a parent may
  /// execute a native tool name.
  parent : ToolExecutionToken?
}

///|
/// Build one caller-supplied call description.
/// Source: `index.ts:309-335`.
pub fn tool_execution_input(
  call_id~ : @llm.ToolCallId,
  name~ : String,
  arguments~ : Json,
  root_call_id? : @llm.ToolCallId,
  schema? : @llm.ToolSchema,
  agent? : @scope.ScopeKey,
  parent? : ToolExecutionToken,
) -> ToolExecutionInput {
  { call_id, root_call_id, name, schema, arguments, agent, parent, }
}

///|
/// One pipeline execution: the caller's description plus the two facts the
/// registry owns.
/// Source: `index.ts:376-381` `ToolExecution`. `ToolExecution extends
/// ToolExecutionInput` in TS; MoonBit structs do not inherit, so the seven
/// input fields are repeated (`types.mbt` flattens the same way for
/// `PtcDispatchEventData`) and `rootCallId` narrows to required, which is what
/// the TS `extends` does.
pub(all) struct ToolExecution {
  call_id : @llm.ToolCallId
  /// Root model-requested call, resolved for every root and nested execution.
  root_call_id : @llm.ToolCallId
  name : String
  schema : @llm.ToolSchema?
  arguments : Json
  agent : @scope.ScopeKey?
  parent : ToolExecutionToken?
  /// Registry-assigned identity shared with nested calls only as their opaque
  /// `parent` token.
  token : ToolExecutionToken
}

///|
/// The caller description this execution was built from.
/// Source: `index.ts:376` — the structural supertype read back off the extended
/// object.
pub fn ToolExecution::input(self : ToolExecution) -> ToolExecutionInput {
  {
    call_id: self.call_id,
    root_call_id: Some(self.root_call_id),
    name: self.name,
    schema: self.schema,
    arguments: self.arguments,
    agent: self.agent,
    parent: self.parent,
  }
}

///|
/// Scheduling mode for one pending call. `Parallel` may overlap with siblings;
/// `Exclusive` runs alone and forms an ordering barrier.
/// Source: `index.ts:341-343` `ToolExecutionMode` — the object-tagged union,
/// neither arm of which carries a field.
pub(all) enum ToolExecutionMode {
  Parallel
  Exclusive
} derive(Eq, Debug)

///|
/// The mode's wire tag.
/// Source: `index.ts:341-343` — the `kind` discriminant.
pub fn ToolExecutionMode::kind(self : ToolExecutionMode) -> String {
  match self {
    Parallel => "parallel"
    Exclusive => "exclusive"
  }
}

///|
/// One internal PTC mode projection: the model-facing schema plus the canonical
/// output schema.
/// Source: `ts-types.ts:13-16` `ToolSdkSchema`.
///
/// Declared here rather than in a renderer module because it is the registry's
/// projection (`sdkSchemas`) and needs nothing from a renderer; the renderer
/// table below consumes it.
pub(all) struct ToolSdkSchema {
  name : String
  description : String
  parameters : Json
  /// Validated canonical value returned by the tool binding.
  output : Json
} derive(Eq, Debug)

///|
/// One registered SDK renderer: the whole `tools:sdk` section text for a set of
/// schemas, in the language it renders, for the runtime's program syntax.
/// Source: `index.ts:62` —
/// `Record<string, (schemas: ToolSdkSchema[], programFormat: 'function-body' | 'repl') => string>`
/// (the `programFormat` parameter is upstream 0.2.1: a `function-body` runtime
/// SDK shows `return`-based output instructions, a REPL runtime shows
/// statement output).
pub type SdkRenderer = (Array[ToolSdkSchema], PtcProgramFormat) -> String

///|
/// The renderer table, keyed by runtime language.
///
/// Module-global exactly as `SDK_RENDERERS` is (`index.ts:54`): the table is
/// deployment wiring, not per-runtime state, and `wireSchemas` reads it by
/// language on every assembly. It starts empty because the two modules that
/// populate it in TS are not ported (see the file header); a deployment
/// registers its renderers once, before mounting the registry, and
/// `sdk_renderer_languages` is what the rejection message lists.
let sdk_renderers : Map[String, SdkRenderer] = Map([])

///|
/// Register the renderer for one runtime language, replacing any previous one.
/// Source: `index.ts:54-57` — the table's two static entries.
pub fn register_sdk_renderer(language : String, renderer : SdkRenderer) -> Unit {
  sdk_renderers[language] = renderer
}

///|
/// The renderer registered for one runtime language, or `None`.
///
/// `Object.hasOwn`'s own-property read has no counterpart: `Map::get` cannot
/// reach an inherited member, so a language named `toString` or `constructor`
/// is simply absent — the branch that guard exists to take.
/// Source: `index.ts:1031`.
pub fn sdk_renderer(language : String) -> SdkRenderer? {
  sdk_renderers.get(language)
}

///|
/// The languages with a registered renderer, in registration order.
/// Source: `index.ts:1033` — `Object.keys(SDK_RENDERERS)`.
pub fn sdk_renderer_languages() -> Array[String] {
  sdk_renderers.keys().to_array()
}

///|
/// One scope's complete registry view, derived in a single layer traversal.
/// Source: `index.ts:696-703` `ToolView`.
priv struct ToolView {
  /// Visible definitions after restrictions, scoped shadowing, and transport
  /// insertion.
  visible : Map[String, ToolDefinition]
  /// The registrations behind `visible` rows. The reserved transport is
  /// inserted without one, so its absence means "core presentation
  /// infrastructure", not "conditional".
  registrations : Map[String, ToolRegistration]
  /// Pre-restriction capability names used by prompt-order validation.
  known_names : Array[String]
  /// Current global names that a scoped restriction may name.
  restrictable_names : Array[String]
  /// Why the reserved transport could not be built, when this scope's mode
  /// presents one.
  ///
  /// TS inserts the transport unconditionally for a non-native mode
  /// (`index.ts:1195-1197`) and resolves the language LATER, when
  /// `wireSchemas` projects the schema (`index.ts:1001`), where
  /// `resolveFlavor` throws for a language the flavor table does not know
  /// (`ptc.ts:153-156`). A MoonBit definition holds its description and
  /// parameters as plain values, so the port has to resolve at view time
  /// instead — and a view-time failure that nobody reports would be a
  /// fail-open: `wire_schemas` would contribute no schema for `run_code` while
  /// `collapse_section` still stated the run_code-only rule, and the assembly
  /// would succeed. Carrying the reason on the view is what lets
  /// `wire_schemas` report the same rejection at the same boundary TS raises
  /// it at.
  transport_failure : String?
}

///|
/// One scope's complete tool-registry contribution.
/// Source: `index.ts:716-757` `ToolLayer`.
pub struct ToolLayer {
  priv tools : @scope.NamedEntries[ToolRegistration]
  priv restrictions : @scope.AnonymousEntries[CompiledToolRestriction]
  priv guards : @scope.AnonymousEntries[ToolGuard]
  /// Presentation this scope's agent declared for itself, shadowing the
  /// deployment default. One cell rather than an entry table: two answers to
  /// "which form does the model see" is a contradiction, not a merge.
  ///
  /// Mutable on the layer rather than held in a table because `presentAs`
  /// writes exactly one and its disposer clears it; the registration is the
  /// only writer, and it clears what it set.
  priv mut declared_mode : ToolPresentationMode?
}

///|
/// Create one layer with diagnostics specific to its ownership scope.
/// Source: `index.ts:727-732` — the `NamedEntries` duplicate message, whose
/// text differs only in whether the registration is global.
pub fn ToolLayer::new(scope : @scope.ScopeKey?) -> ToolLayer {
  let duplicate_error = fn(name : String) -> String {
    match scope {
      None =>
        "tool \"" +
        name +
        "\" is already registered (for a per-agent variant, register through that agent's `agent.ctx` instead)"
      Some(_) => "tool \"" + name + "\" is already registered in this scope"
    }
  }
  {
    tools: @scope.NamedEntries::new(duplicate_error),
    restrictions: @scope.AnonymousEntries::new(),
    guards: @scope.AnonymousEntries::new(),
    declared_mode: None,
  }
}

///|
/// Whether every contribution table in this aggregate layer is empty.
/// Source: `index.ts:734-738` `isEmpty`.
pub impl @scope.ScopeLayer for ToolLayer with fn is_empty(self) {
  self.tools.is_empty() &&
  self.restrictions.is_empty() &&
  self.guards.is_empty() &&
  self.declared_mode is None
}

///|
/// Whether every compiled restriction in this layer admits a global tool name.
/// Source: `index.ts:740-746` `admits`.
fn ToolLayer::admits(self : ToolLayer, name : String) -> Bool {
  let filters = self.restrictions.values()
  while filters.next() is Some(filter) {
    if !filter.admits(name) {
      return false
    }
  }
  true
}

///|
/// First monotonic denial from this layer's live guard registrations.
/// Source: `index.ts:748-754` `guardReason`.
fn ToolLayer::guard_reason(
  self : ToolLayer,
  exec : ToolExecution,
) -> ToolGuardDenial? {
  let guards = self.guards.values()
  while guards.next() is Some(check) {
    match check(exec) {
      Some(denial) => return Some(denial)
      None => ()
    }
  }
  None
}

///|
/// One registered `tools/change` listener.
/// Source: `index.ts:201` — the notification's `void` signature, extended so a
/// listener can reject the change the way a throwing TS listener does out of
/// `emit`.
priv struct ChangeHook {
  id : Int
  callback : () -> Result[Unit, String]
}

///|
/// The `tools/change` fan-out.
/// Source: `index.ts:201` and `:815` — emitted when a tool was registered or
/// unregistered, or a scoped restriction changed. An UNFILTERED
/// registry-subject notification, deliberately not scope-filtered dispatch: a
/// global change concerns every agent's next assembly, so a scoped listener
/// sees every change, not just its own scope's.
pub struct ToolChangeBus {
  priv hooks : Array[ChangeHook]
  priv mut next_id : Int
}

///|
/// Create an empty notification fan-out.
pub fn ToolChangeBus::new() -> ToolChangeBus {
  { hooks: [], next_id: 0, }
}

///|
/// Register a listener that may reject a change. Registration order is delivery
/// order, and the disposer names its own registration.
/// Source: `events.ts:288-302` — the `on` the spec subscribes through.
pub fn ToolChangeBus::on(
  self : ToolChangeBus,
  listener : () -> Result[Unit, String],
) -> () -> Unit {
  let id = self.next_id
  self.next_id = id + 1
  self.hooks.push({ id, callback: listener, })
  fn() {
    let mut found = -1
    for index, hook in self.hooks {
      if found < 0 && hook.id == id {
        found = index
      }
    }
    if found >= 0 {
      let _ = self.hooks.remove(found)
    }
  }
}

///|
/// Deliver one change to every listener in registration order, stopping at the
/// first rejection.
/// Source: `index.ts:815` — the notification `ScopedLayers` runs after a
/// registration or disposal. TS emits into Cordis, where a throwing listener
/// rejects the registration that emitted; the port reports the same first
/// failure.
pub fn ToolChangeBus::emit(self : ToolChangeBus) -> Result[Unit, String] {
  for hook in self.hooks {
    match (hook.callback)() {
      Err(message) => return Err(message)
      Ok(_) => ()
    }
  }
  Ok(())
}

///|
/// The prompt statement of the `ptc` executor collapse.
/// Source: `index.ts:52` `PTC_ONLY_INSTRUCTION`. Names the consequence (the
/// call fails) and the route (inside the program), because a rule the model can
/// only discover by being denied is one it corrects too late.
pub let ptc_only_instruction : String = "`" +
  RUN_CODE_NAME +
  "` is the only tool you can call directly — a tool call naming any other tool fails. Reach every tool the SDK declares below from inside the program."

///|
/// The `tools:sdk` prompt section name.
/// Source: `index.ts:878` — the section the registry registers.
pub let sdk_section_name : String = "tools:sdk"

///|
/// The `tools:ptc-only` prompt section name.
/// Source: `index.ts:858` — the section the registry registers.
pub let ptc_only_section_name : String = "tools:ptc-only"

///|
/// Tool registry and presentation modes. Scoped registrations shadow globals;
/// one visibility resolver feeds presentation, lookup, and the wire.
/// Source: `index.ts:789-1332` `ToolRuntime`, restricted to the registry half.
///
/// `V` is the host's service value type. `prompt_of` is the host's
/// `ctx.systemPrompt` read: TS reaches it through Cordis's tracker, which
/// rewrites the instance's `ctx` to whichever context performed the read, so
/// the port takes the resolver `SystemPrompt::from_context` already is and
/// re-reads it per use — the same `at` / `from_context` idiom stage 4
/// established (`system-prompt/support_test.mbt:20-27`).
pub struct ToolRuntime[V] {
  priv layers : @scope.ScopedLayers[ToolLayer]
  priv changes : ToolChangeBus
  priv service : @cordis.Service[V]
  priv accessor : @cordis.Context[V]
  priv prompt_of : (@cordis.Context[V]) -> @system_prompt.SystemPrompt[V]?
  /// The host's `ctx.approval` read: the typed accessor that narrows the
  /// context's service value to the approval service stage 9 asks through.
  /// TS reads `ctx.get('approval')` opportunistically at use time
  /// (`index.ts:1701`), so an unmount mid-session degrades on the NEXT ask
  /// rather than at construction; this resolver is read at the same point for
  /// the same reason, and `None` is "no approval channel composed", which
  /// degrades to a denial.
  priv approval_of : (@cordis.Context[V]) -> ApprovalService?
  /// Presentation for scopes that declare none; `present_as` shadows it per
  /// scope.
  priv default_mode : ToolPresentationMode
  priv max_parallel_sub_calls : Int
  /// The runtime's mutable state, shared by every view of this registry.
  ///
  /// TS has ONE `ToolRuntime` instance and Cordis's tracker rewrites its `ctx`
  /// per read; the port models that with `at`, which rebuilds the immutable
  /// half and carries this half over BY REFERENCE — a struct with `mut` fields
  /// is a reference, so a mount on one view is a mount on all of them. Copying
  /// the fields instead would give each view its own slot, and a runtime
  /// mounted through `scope.ctx.tools` would be invisible to the provider the
  /// constructor registered.
  priv state : RuntimeState[V]
}

///|
/// The registry's mutable state: the lazily built PTC presentation transport,
/// the seams mounted for it, the token sequence, and — from stage 9 — the three
/// execution waterfalls, the `tools/result` fan-out, and the contained-failure
/// sink.
///
/// This is where stage 9's per-registry tables live rather than on
/// `ToolRuntime` itself, because `at` hands this half over BY REFERENCE: a
/// listener registered through `scope.ctx.tools` must be visible to the
/// provider-facing view the pipeline dispatches through, exactly as a Cordis
/// listener registered on one context still fires for the instance that context
/// resolves. Copying them per view would give each view its own empty tables.
priv struct RuntimeState[V] {
  /// Reserved presentation transport, kept outside the filterable registration
  /// layers. Built on first need rather than at construction: which agents run
  /// a PTC mode is no longer known when the service is constructed, and the
  /// transport is stateless beyond its closures over this runtime.
  mut ptc_transport : ToolDefinition?
  /// The `run_code` transport's dispatch half, injected by the execution stage.
  /// `None` until stage 9 mounts one; the transport's `execute` reports that
  /// absence rather than fabricating a result.
  mut ptc_dispatch : PtcDispatchSeam?
  /// The mounted PTC runtime seam, read at use time (see `require_ptc_runtime`).
  /// `None` is "no runtime mounted", which a non-native mode rejects.
  mut ptc_runtime : PtcRuntimeSeam?
  /// Token identities minted so far, so `mint_token` never repeats one.
  mut next_token_id : Int
  /// Registration identities minted so far, so a resolved set can tell a
  /// removed registration from a same-name replacement.
  mut next_registration_id : Int
  /// The ordered `tools/pre-execute` gate.
  /// Source: `index.ts:146`; hosted here by the registry's own typed-table
  /// pattern (see the file header).
  pre_execute : PreExecuteWaterfall[V]
  /// The around-dispatch `tools/execute` chain.
  /// Source: `index.ts:157`.
  execute : ExecuteWaterfall[V]
  /// The ordered `tools/post-execute` chain.
  /// Source: `index.ts:169`.
  post_execute : PostExecuteWaterfall[V]
  /// The `tools/result` notification.
  /// Source: `index.ts:191`; a scope-filtered `emit`, never a waterfall.
  results : ResultBus[V]
  /// Where contained listener failures are reported — the port's
  /// `ctx.logger.warn` (`index.ts:1675`). The default discards them.
  mut warning_sink : (String) -> Unit
}

///|
/// One step's admitted registrations, also used by nested PTC calls.
/// Source: `contracts.ts:126-136` `ResolvedToolSet`.
///
/// Holding the current view as a thunk rather than the runtime keeps this
/// record independent of the host's service value type; every read re-resolves
/// against the live layers, which is what makes restrictions and removals take
/// effect within the step.
pub struct ResolvedToolSet {
  /// The requesting agent; another scope is never admitted.
  priv agent : @scope.ScopeKey
  /// Definitions admitted when the step resolved.
  priv admitted : Map[String, ToolDefinition]
  /// The registration identity behind each admitted row, where it has one.
  priv identities : Map[String, Int]
  /// Admission closed by `dispose`.
  priv mut closed : Bool
  /// Re-resolve the agent's current view for a live visibility check.
  priv current : () -> ToolView
}

///|
/// Close step admission permanently. After this, the set admits nothing.
/// Source: `contracts.ts:129-131` `dispose`.
pub fn ResolvedToolSet::dispose(self : ResolvedToolSet) -> Unit {
  self.closed = true
}

///|
/// Read admitted registrations that remain visible in their original scope.
/// Source: `contracts.ts:133-136` `view`.
///
/// A removed or same-name-replaced registration is excluded, so a call naming
/// it takes the historical `UNKNOWN_TOOL` path instead of running a substitute.
pub fn ResolvedToolSet::view(
  self : ResolvedToolSet,
  scope? : @scope.ScopeKey,
) -> Map[String, ToolDefinition] {
  let visible : Map[String, ToolDefinition] = Map([])
  let same_agent = match scope {
    Some(scope) => scope == self.agent
    None => false
  }
  if self.closed || !same_agent {
    return visible
  }
  let current = (self.current)()
  for entry in self.admitted {
    let name = entry.0
    // The visible row must still be the admitted registration's own: a nearer
    // scope's same-name registration shadows it, and a removed one leaves
    // nothing. The current view applies restrictions, so a restricted-away row
    // is absent here and reappears when the restriction is lifted.
    let identity = self.identities.get(name)
    match current.registrations.get(name) {
      Some(registration) =>
        if identity is Some(id) &&
          id == registration.id &&
          current.visible.get(name) is Some(_) {
          visible[name] = entry.1
        }
      None =>
        // No registration behind the admitted row means the reserved
        // transport, which is admitted while the current view still presents
        // one.
        if identity is None && current.visible.get(name) is Some(_) {
          visible[name] = entry.1
        }
    }
  }
  visible
}

///|
/// The `run_code` transport's dispatch half — the bridge that runs a program
/// and returns its canonical value.
///
/// This is the trait seam the stage's known risks call for: `createRunCodeTool`
/// (`ptc.ts:289-763`) drives `PtcRuntime.run`, `session.append`,
/// `approveEscalation` and Promise concurrency, none of which reduce to the
/// synchronous model, and it is stage 9's. What the registry needs from it is
/// one function with the same shape as any other tool body, because the
/// transport it mints IS a `ToolDefinition`.
pub(all) struct PtcDispatchSeam {
  execute : (Json, ToolRunContext) -> Json raise Error
}

///|
/// Build one dispatch seam.
pub fn ptc_dispatch_seam(
  execute : (Json, ToolRunContext) -> Json raise Error,
) -> PtcDispatchSeam {
  { execute, }
}

///|
/// Build the registry on `ctx` and register the prompt contributions its mode
/// calls for.
/// Source: `index.ts:828-857` `constructor`. `Config` is taken already
/// resolved, so `mode` is always present and `maxParallelSubCalls` is
/// validated here rather than by a Loader schema.
pub fn[V] ToolRuntime::new(
  ctx : @cordis.Context[V],
  prompt_of : (@cordis.Context[V]) -> @system_prompt.SystemPrompt[V]?,
  approval_of? : (@cordis.Context[V]) -> ApprovalService?,
  config? : ToolConfig,
) -> Result[ToolRuntime[V], String] {
  let approval_of = match approval_of {
    Some(resolve) => resolve
    None => fn(_ctx) { None }
  }
  let config = match config {
    Some(config) => config
    None => ToolConfig::new()
  }
  let max_parallel_sub_calls = match
    resolve_max_parallel_sub_calls(Some(config.max_parallel_sub_calls)) {
    Err(message) => return Err(message)
    Ok(value) => value
  }
  let changes = ToolChangeBus::new()
  let layers = match
    @scope.ScopedLayers::new(fn(scope) { Ok(ToolLayer::new(scope)) }, fn() {
      changes.emit()
    }) {
    Err(message) => return Err(message)
    Ok(layers) => layers
  }
  let runtime : ToolRuntime[V] = {
    layers,
    changes,
    service: @cordis.Service::new(ctx, tools_service),
    accessor: ctx,
    prompt_of,
    approval_of,
    default_mode: config.mode,
    max_parallel_sub_calls,
    state: {
      ptc_transport: None,
      ptc_dispatch: None,
      ptc_runtime: None,
      next_token_id: 0,
      next_registration_id: 0,
      pre_execute: ToolWaterfall::new(pre_execute_event),
      execute: ToolWaterfall::new(execute_event),
      post_execute: ToolWaterfall::new(post_execute_event),
      results: ResultBus::new(result_event),
      warning_sink: fn(_message) { () },
    },
  }
  let prompt = match runtime.prompt_for(ctx) {
    Some(prompt) => prompt
    None =>
      return Err(
        "tools requires a systemPrompt service: load @deepseek-ai/dsh-system-prompt first",
      )
  }
  let _ = prompt.tools(fn(context) {
    // A caller that resolved this step's tool set supplies the whole provider
    // result through the context, so the step's admission decides the declared
    // schemas. Upstream reaches the same place through a module-augmented
    // `AssembleContext.toolSet` (`index.ts:915`); a MoonBit struct cannot be
    // augmented from another package, so the port carries a provider thunk.
    match context.tool_provider {
      Some(provider) => provider()
      None => {
        let scope = context.scope
        runtime.wire_schemas(scope?)
      }
    }
  })
  if runtime.default_mode != Native {
    let _ = prompt.section(runtime.collapse_section())
    let _ = prompt.section(runtime.sdk_section())
  }
  Ok(runtime)
}

///|
/// The context this handle currently registers through.
pub fn[V] ToolRuntime::accessor(self : ToolRuntime[V]) -> @cordis.Context[V] {
  self.accessor
}

///|
/// The same registry as seen from `ctx` — the port of `ctx.tools`.
/// Source: `index.ts:789` — `super(ctx, 'tools')` plus Cordis's tracker, which
/// rebinds `this.ctx` on each read.
pub fn[V] ToolRuntime::at(
  self : ToolRuntime[V],
  ctx : @cordis.Context[V],
) -> ToolRuntime[V] {
  {
    layers: self.layers,
    changes: self.changes,
    service: self.service,
    accessor: ctx,
    prompt_of: self.prompt_of,
    approval_of: self.approval_of,
    default_mode: self.default_mode,
    max_parallel_sub_calls: self.max_parallel_sub_calls,
    state: self.state,
  }
}

///|
/// Store this handle as this context's `tools` service.
/// Source: `index.ts:789` — `super(ctx, 'tools')` registers the instance
/// through `ctx.reflect.provide`. As with `SystemPrompt::register`, the port
/// cannot register itself: the context's value type is the host's, so the host
/// supplies the wrapper that puts the handle into it.
pub fn[V] ToolRuntime::register_service(
  self : ToolRuntime[V],
  wrap : (ToolRuntime[V]) -> V,
) -> Result[@cordis.Disposable, @cordis.RegistryError] {
  self.service.register(wrap(self))
}

///|
/// Resolve the handle this context holds under `tools`.
/// Source: `index.ts:789` with the proxy read `ctx.tools`; `unwrap` is the
/// host's inverse of the `wrap` it registered with.
pub fn[V] ToolRuntime::from_context(
  ctx : @cordis.Context[V],
  unwrap : (V) -> ToolRuntime[V]?,
) -> ToolRuntime[V]? {
  match ctx.get(tools_service) {
    Some(value) =>
      match unwrap(value) {
        Some(runtime) => Some(runtime.at(ctx))
        None => None
      }
    None => None
  }
}

///|
/// Register a listener for registry changes.
/// Source: `index.ts:201` — `ctx.on('tools/change', listener)`.
pub fn[V] ToolRuntime::on_change(
  self : ToolRuntime[V],
  listener : () -> Result[Unit, String],
) -> () -> Unit {
  self.changes.on(listener)
}

///|
/// Install the `run_code` dispatch half, replacing any previous one.
/// Source: `index.ts:925-940` — `createRunCodeTool(this, {...})`, whose
/// `requireRuntime` / `resolveSandboxPolicy` / `peekApprover` callbacks are the
/// seam this record replaces.
pub fn[V] ToolRuntime::install_ptc_dispatch(
  self : ToolRuntime[V],
  dispatch : PtcDispatchSeam,
) -> Unit {
  self.state.ptc_dispatch = Some(dispatch)
  // The transport was minted, or would be minted, against the previous
  // dispatch; drop it so the next read rebuilds it.
  self.state.ptc_transport = None
}

///|
/// Mount a PTC runtime seam on `ctx`, or clear it.
///
/// TS reads `ctx.ptcRuntime` at use time rather than through a static `inject`
/// entry, because an inject entry would hold `ctx.tools` — and every tool
/// plugin behind it — hostage to a PTC runtime existing even under
/// `mode: 'native'` (`index.ts:1012-1020`). The port keeps that read-at-use
/// shape with an explicit slot on the runtime, which is what the host fills.
pub fn[V] ToolRuntime::mount_ptc_runtime(
  self : ToolRuntime[V],
  runtime : PtcRuntimeSeam?,
) -> Unit {
  self.state.ptc_runtime = runtime
  self.state.ptc_transport = None
}

///|
/// The systemPrompt handle for `ctx`, or `None` when the host has not mounted
/// one. TS reaches `ctx.systemPrompt` at use time for the same reason the PTC
/// runtime is read at use time.
fn[V] ToolRuntime::prompt_for(
  self : ToolRuntime[V],
  ctx : @cordis.Context[V],
) -> @system_prompt.SystemPrompt[V]? {
  (self.prompt_of)(ctx)
}

///|
/// Mint the next execution token. Distinct per call, as `Symbol()` is.
/// Source: `index.ts:1875-1877` `createExecutionToken`, called from `:1372`.
/// Published rather than private because the minting call site is stage 9's.
pub fn[V] ToolRuntime::mint_token(self : ToolRuntime[V]) -> ToolExecutionToken {
  let id = self.state.next_token_id
  self.state.next_token_id = id + 1
  tool_execution_token("token:" + id.to_string())
}

///|
/// The presentation one scope's agent sees: its own declaration, else the
/// deployment default.
/// Source: `index.ts:902-910` `modeFor`.
///
/// Nearest scope wins along the chain: a preset's standing declaration covers
/// every agent parented under it. The mode decides what the model SEES, which
/// is exactly the class of fact the chain inherits.
pub fn[V] ToolRuntime::mode_for(
  self : ToolRuntime[V],
  scope? : @scope.ScopeKey,
) -> ToolPresentationMode {
  let layers = self.layers.chain_layers(scope)
  let mut index = layers.length() - 1
  while index >= 0 {
    match layers[index].declared_mode {
      Some(mode) => return mode
      None => ()
    }
    index = index - 1
  }
  self.default_mode
}

///|
/// The prompt statement of the `ptc` executor collapse, registered wherever
/// `sdkSection` is and rendering empty outside an effective `ptc`.
///
/// Every tool contributes its own guidance section naming its tool, none of
/// them qualify how that tool is reached, and they all render before the SDK.
/// Without this the model reads a catalog of tools it is told to use and no
/// statement that only `run_code` may be called. Its order places the rule
/// before that guidance rather than after it.
///
/// Native scopes render no instruction (upstream 0.2.1: the `both` mode that
/// used to render empty here is gone, and a native scope executes the calls
/// the rule would forbid).
/// Source: `index.ts:866-875` `collapseSection`.
pub fn[V] ToolRuntime::collapse_section(
  self : ToolRuntime[V],
) -> @system_prompt.PromptSection {
  let prompt = self.prompt_for(self.accessor)
  let order = match prompt {
    Some(prompt) => prompt.get_section_order("PTC_ONLY")
    None => None
  }
  {
    name: ptc_only_section_name,
    order: match order {
      Some(order) => order
      None => 0.0
    },
    // The SAME predicate the executor denies by, so the prompt cannot state a
    // rule the registry does not enforce (see `collapses`).
    text: @system_prompt.PromptText::Dynamic(fn(context) {
      let scope = context.scope
      if self.mode_for(scope?) is Ptc {
        ptc_only_instruction
      } else {
        ""
      }
    }),
    interpolate: None,
    complete: None,
    replacement: None,
    retirement: None,
  }
}

///|
/// The generated-SDK prompt section, registered globally by a PTC mode
/// deployment and per scope by `present_as`.
///
/// The body regenerates from the CALLING scope, and renders empty for an agent
/// presenting natively — an agent that opted out under a PTC mode deployment
/// still sees the global registration, and an empty section is dropped from the
/// rendered prompt.
/// Source: `index.ts:876-895` `sdkSection`.
///
/// The TS body throws when the runtime is missing or its language has no
/// renderer. Here that rejection is carried by `wireSchemas`, which
/// `SystemPrompt::assemble` consults BEFORE it resolves any section text, so an
/// assembly that would fail never reaches this body; the empty string is the
/// unreachable second guard, not a degradation.
pub fn[V] ToolRuntime::sdk_section(
  self : ToolRuntime[V],
) -> @system_prompt.PromptSection {
  let prompt = self.prompt_for(self.accessor)
  let order = match prompt {
    Some(prompt) => prompt.get_section_order("TOOLS_SDK")
    None => None
  }
  {
    name: sdk_section_name,
    order: match order {
      Some(order) => order
      None => 0.0
    },
    interpolate: Some(false),
    // Regenerate from the calling scope's visible tools in stable order.
    text: @system_prompt.PromptText::Dynamic(fn(context) {
      let scope = context.scope
      let mode = self.mode_for(scope?)
      if mode is Native {
        return ""
      }
      match self.require_ptc_runtime(mode) {
        Err(_) => ""
        Ok(runtime) =>
          match sdk_renderer(runtime.language) {
            Some(render) =>
              render(self.sdk_schemas(scope?), runtime.program_format)
            None => ""
          }
      }
    }),
    complete: None,
    replacement: None,
    retirement: None,
  }
}

///|
/// Resolve the PTC runtime or report the actionable misconfiguration.
/// Source: `index.ts:1026-1036` `requirePtcRuntime`.
///
/// Read at use time (assembly), NOT via static `inject`: an inject entry would
/// hold `ctx.tools` — and every tool plugin behind it — hostage to a PTC
/// runtime existing even under `mode: 'native'`.
pub fn[V] ToolRuntime::require_ptc_runtime(
  self : ToolRuntime[V],
  mode : ToolPresentationMode,
) -> Result[PtcRuntimeSeam, String] {
  let runtime = match self.state.ptc_runtime {
    Some(runtime) => runtime
    None =>
      return Err(
        "dsh-tools: mode \"" +
        mode.name() +
        "\" requires a PTC runtime — load a ctx.ptcRuntime implementation (e.g. @deepseek-ai/dsh-ptc-runtime-node) or set tools mode to \"native\"",
      )
  }
  if sdk_renderer(runtime.language) is None {
    let known : Array[String] = []
    for language in sdk_renderer_languages() {
      known.push(quoted(language))
    }
    return Err(
      "dsh-tools: no SDK renderer registered for runtime language " +
      quoted(runtime.language) +
      " (known: " +
      known.join(", ") +
      ")",
    )
  }
  Ok(runtime)
}

///|
/// Present the calling scope's tools in `mode` instead of the deployment
/// default. Nearest scope on the chain wins, so a preset's standing declaration
/// covers every agent joined under it.
///
/// Scoped only, and one declaration per scope: this is how an agent preset
/// composes PTC mode agents beside native ones in the same process, and a
/// process-global override would be the `mode` config field instead.
/// Source: `index.ts:954-981` `presentAs`.
pub fn[V] ToolRuntime::present_as(
  self : ToolRuntime[V],
  mode : ToolPresentationMode,
) -> Result[@cordis.Disposable, String] {
  let ctx = self.accessor
  match @scope.scope_of(ctx) {
    Some(_) => ()
    None =>
      return Err(
        "tools.presentAs() requires a scoped context (agent.ctx): a context-global presentation is the `mode` config field on the tools row",
      )
  }
  let prompt = match self.prompt_for(ctx) {
    Some(prompt) => prompt
    None =>
      return Err(
        "tools requires a systemPrompt service: load @deepseek-ai/dsh-system-prompt first",
      )
  }
  let failure : Ref[String?] = { val: None, }
  let undo_mode : Ref[() -> Unit] = { val: fn() {  }, }
  let undos : Array[@cordis.Disposable] = []
  let dispose = ctx.effect(fn(effect_scope) {
    // `index.ts:966-975`: declare the mode on the exact scope's layer, refusing
    // a second declaration for a scope that already made one.
    match
      self.layers.effect(ctx, fn(layer) {
        match layer.declared_mode {
          Some(existing) =>
            Err(
              "tools.presentAs(\"" +
              mode.name() +
              "\") conflicts with \"" +
              existing.name() +
              "\" already declared for this scope; one composition selects one presentation",
            )
          None => {
            layer.declared_mode = Some(mode)
            Ok(fn() { layer.declared_mode = None })
          }
        }
      }) {
      Err(message) => {
        failure.val = Some(message)
        return
      }
      Ok(undo) => undo_mode.val = undo
    }
    // The SDK and collapse sections are per scope for the same reason the mode
    // is. Under a deployment that already defaults to PTC mode this shadows the
    // global registration with an identical body, which costs nothing and keeps
    // one rule instead of a case analysis.
    if mode != Native {
      for section in [self.collapse_section(), self.sdk_section()] {
        match prompt.section(section) {
          Err(message) => {
            failure.val = Some(message)
            return
          }
          Ok(undo) => undos.push(undo)
        }
      }
    }
    // Clearing the mode here is the undo the TS generator would have run on
    // the way out: it is the layer registration this composite owns.
    effect_scope.push(fn() {
      for undo in undos {
        undo()
      }
      (undo_mode.val)()
    })
  })
  match failure.val {
    Some(message) => {
      // The composite unwinds what it already registered, exactly as a
      // generator's `yield` unwinds on the way out.
      for undo in undos {
        undo()
      }
      (undo_mode.val)()
      Err(message)
    }
    None => Ok(dispose)
  }
}

///|
/// Build one scope's wire schemas and names for prompt-order validation.
/// Restrictions do not make known tools invalid, but a mode collapse does.
/// Source: `index.ts:988-1009` `wireSchemas`.
pub fn[V] ToolRuntime::wire_schemas(
  self : ToolRuntime[V],
  scope? : @scope.ScopeKey,
  tool_set? : ResolvedToolSet,
) -> @system_prompt.ToolProviderResult {
  let view = self.view(scope?)
  let mode = self.mode_for(scope?)
  if mode is Native {
    let schemas : Array[@llm.ToolSchema] = []
    for definition in self.definitions(scope?, tool_set?) {
      schemas.push(project_tool_schema(definition, false))
    }
    return @system_prompt.ToolProviderResult::new(
      schemas,
      known_names=view.known_names,
    )
  }
  // Validate the runtime language BEFORE projecting schemas: `project_tool_schema` reads
  // run_code's language-aware description and parameters, whose own
  // flavor-table guard would otherwise surface first. This keeps the
  // renderer-table rejection the canonical assembly-time error for a language
  // with no SDK renderer.
  match self.require_ptc_runtime(mode) {
    Err(message) =>
      return @system_prompt.ToolProviderResult::new([], failure=message)
    Ok(_) => ()
  }
  // The reserved transport's schema is projected from here, and the projection
  // is the second thing that can fail: the renderer table and the run_code
  // flavor table are separate (the former is open so a deployment can supply
  // the renderers this stage does not port), and a language with a renderer but
  // no flavor has no schema to project. TS reaches the same conclusion by
  // throwing out of `schemaOf` at this point (`index.ts:1000-1001`); reporting
  // it as the assembly's failure is what keeps a `ptc` deployment from
  // assembling a prompt that names a tool it does not carry.
  match view.transport_failure {
    Some(message) =>
      return @system_prompt.ToolProviderResult::new([], failure=message)
    None => ()
  }
  // `ptc` sends only `run_code` (upstream 0.2.1 removed `both`, so the
  // non-native projection is exactly the reserved transport — `index.ts:1033`
  // filters the visible schemas to `run_code` for every non-native mode).
  let schemas : Array[@llm.ToolSchema] = []
  for definition in self.definitions(scope?, tool_set?) {
    let schema = project_tool_schema(definition, false)
    if schema.name == RUN_CODE_NAME {
      schemas.push(schema)
    }
  }
  @system_prompt.ToolProviderResult::new(schemas, known_names=[RUN_CODE_NAME])
}

///|
/// Register globally or in the calling agent scope. Scoped tools shadow
/// globals; duplicates within one layer and the reserved `run_code` name fail.
/// Source: `index.ts:1043-1071` `register`.
///
/// The TS structural guards on `output` (`:1046-1050`) are deleted rather than
/// ported: `ToolDefinition` declares all three members at their declared types,
/// so no value can reach here malformed. See the file header.
pub fn[V] ToolRuntime::register(
  self : ToolRuntime[V],
  definition : ToolDefinition,
  options? : ToolRegistrationOptions,
) -> Result[@cordis.Disposable, String] {
  let name = definition.name
  assert_supported_json_schema(definition.output.schema) catch {
    error => return Err(error.message())
  }
  match definition.timeout_ms {
    Some(timeout_ms) =>
      if timeout_ms <= 0 {
        return Err(
          "tool \"" + name + "\" timeoutMs must be a positive finite number",
        )
      }
    None => ()
  }
  // Reserved unconditionally: any agent may select a code mode for itself, so a
  // name free to take under the deployment default would become a collision the
  // moment a preset mounted.
  if name == RUN_CODE_NAME {
    return Err(
      "tool name \"" +
      RUN_CODE_NAME +
      "\" is reserved for the PTC mode presentation transport and cannot be registered or shadowed",
    )
  }
  let when = match options {
    Some(options) => options.when
    None => None
  }
  let id = self.state.next_registration_id
  self.state.next_registration_id = id + 1
  self.layers.effect(self.accessor, fn(layer) {
    layer.tools.insert(name, { definition, when, id, })
  })
}

///|
/// Restrict global tools for the calling agent scope. Empty filters, unknown
/// names, scope-local names, and reserved transport names fail. Restrictions
/// intersect; scoped registrations remain visible.
/// Source: `index.ts:1077-1104` `restrict`.
pub fn[V] ToolRuntime::restrict(
  self : ToolRuntime[V],
  filter : ToolRestriction,
) -> Result[@cordis.Disposable, String] {
  let ctx = self.accessor
  let scope = match @scope.scope_of(ctx) {
    Some(scope) => scope
    None =>
      return Err(
        "tools.restrict() requires a scoped context (agent.ctx): a context-global restriction would mask every agent — deny the tool for the intended agent instead",
      )
  }
  let allow = filter.allow
  let deny = filter.deny
  if allow is None && deny is None {
    return Err(
      "tools.restrict({}) is a no-op: pass `allow` and/or `deny` (an empty filter is almost always a materialized-empty-config bug)",
    )
  }
  let compiled = compile_restriction(allow, deny)
  let named : Array[String] = []
  match allow {
    Some(allow) => named.append(allow)
    None => ()
  }
  match deny {
    Some(deny) => named.append(deny)
    None => ()
  }
  if named.contains(RUN_CODE_NAME) {
    return Err(
      "tools.restrict() cannot name reserved PTC mode presentation transport \"" +
      RUN_CODE_NAME +
      "\"; restrict end-capability tools instead",
    )
  }
  let known = self.view(scope~).restrictable_names
  let unknown : Array[String] = []
  for name in named {
    if !known.contains(name) {
      unknown.push(name)
    }
  }
  if unknown.length() > 0 {
    let quoted_unknown : Array[String] = []
    for name in unknown {
      quoted_unknown.push(quoted(name))
    }
    let quoted_known : Array[String] = []
    for name in known.copy() {
      quoted_known.push(name)
    }
    let listing = if quoted_known.length() == 0 {
      "(none)"
    } else {
      // `[...known].sort()` is the default JS sort, which compares UTF-16 code
      // units. MoonBit's builtin `Compare for String` is shortlex (length
      // first), so the shared code-unit comparator is what keeps the listing
      // the same one TS prints.
      let ordered = @system_prompt.stable_sort_by(
        quoted_known, @system_prompt.compare_names,
      )
      ordered.join(", ")
    }
    return Err(
      "tools.restrict() names unknown global tool" +
      (if unknown.length() > 1 { "s " } else { " " }) +
      quoted_unknown.join(", ") +
      "; known global tools: " +
      listing,
    )
  }
  self.layers.effect(ctx, fn(layer) { Ok(layer.restrictions.append(compiled)) })
}

///|
/// Register a monotonic guard after the extensible `tools/pre-execute`
/// waterfall.
///
/// TS spells this method `guard`; `guard` is a reserved word in MoonBit (it
/// introduces a pattern guard) and cannot name a function, so the port keeps
/// the name as close as the grammar allows. The registered value and its
/// contract are unchanged. A plain-context guard applies globally; one registered through
/// `agent.ctx` applies only to that agent. Any matching guard may deny by
/// returning a `ToolGuardDenial`, while no guard can force-allow a call another
/// guard denied.
/// Source: `index.ts:1116-1122` `guard`.
pub fn[V] ToolRuntime::register_guard(
  self : ToolRuntime[V],
  check : ToolGuard,
) -> Result[@cordis.Disposable, String] {
  self.layers.effect(
    self.accessor,
    fn(layer) { Ok(layer.guards.append(check)) },
    notify=false,
  )
}

///|
/// First monotonic denial from the global then the scope chain's guard layers,
/// farthest first.
/// Source: `index.ts:1125-1136` `guardReason`.
///
/// TS keeps this private; the port publishes it because stage 9's scheduler
/// calls it from a sibling module and MoonBit visibility is per package, so a
/// `priv` member could not be reached from `execution.mbt`.
pub fn[V] ToolRuntime::guard_reason(
  self : ToolRuntime[V],
  exec : ToolExecution,
) -> ToolGuardDenial? {
  match self.layers.global().guard_reason(exec) {
    Some(denial) => return Some(denial)
    None => ()
  }
  let agent = match exec.agent {
    Some(agent) => agent
    None => return None
  }
  for layer in self.layers.chain_layers(Some(agent)) {
    match layer.guard_reason(exec) {
      Some(denial) => return Some(denial)
      None => ()
    }
  }
  None
}

///|
/// Resolve every registry fact one scope needs in one layer traversal. The
/// visible map applies restrictions to the INHERITED surface, then the scope's
/// own registrations and the reserved presentation transport; the other sets
/// retain the pre-restriction facts needed by restriction and prompt-order
/// validation.
///
/// A restriction filters what a scope inherits — the global layer and every
/// ancestor layer on its chain — and never what its OWN layer registers. That
/// exemption is what a per-child capability filter has to keep intact: the
/// delegation runtime registers a child's structured-output tool into the
/// child's own layer, and a filter naming the capabilities the child may use
/// must not strip the machinery it answers through.
/// Source: `index.ts:1158-1199` `view`.
///
/// `chain_layers` returns farthest ancestor first with the exact scope LAST
/// (`scope/scope.mbt:146-154` builds the chain exact-scope-first and
/// `chain_layers` walks it backwards), so the exact scope's own layer — the one
/// `peek` reads, and the one layer whose registrations are not inherited — is
/// the last element whenever it exists.
fn[V] ToolRuntime::view(
  self : ToolRuntime[V],
  scope? : @scope.ScopeKey,
) -> ToolView {
  let layers = self.layers.chain_layers(scope)
  let own_present = self.layers.peek(scope) is Some(_)
  let own_index = if own_present { layers.length() - 1 } else { -1 }
  // Inherited surface, nearest ancestor last: a nearer scope's same-name entry
  // shadows a farther one, and the global layer is the farthest.
  let inherited : Map[String, ToolRegistration] = Map([])
  for entry in self.layers.global().tools.entries().to_array() {
    inherited[entry.0] = entry.1
  }
  for index, layer in layers {
    if index == own_index {
      continue
    }
    for entry in layer.tools.entries().to_array() {
      inherited[entry.0] = entry.1
    }
  }
  let visible : Map[String, ToolDefinition] = Map([])
  let registrations : Map[String, ToolRegistration] = Map([])
  let known_names : Array[String] = []
  let restrictable_names : Array[String] = []
  for entry in inherited {
    let name = entry.0
    known_names.push(name)
    restrictable_names.push(name)
    // Restrictions intersect across the whole chain: any scope on it may mask
    // an inherited name for everything nested inside it.
    let mut admitted = true
    for layer in layers {
      if !layer.admits(name) {
        admitted = false
      }
    }
    if admitted {
      visible[name] = entry.1.definition
      registrations[name] = entry.1
    }
  }
  // The scope's own registrations last, shadowing an inherited name and
  // outside the filter above.
  if own_present {
    for entry in layers[own_index].tools.entries().to_array() {
      known_names.push(entry.0)
      visible[entry.0] = entry.1.definition
      registrations[entry.0] = entry.1
    }
  }
  // Presentation infrastructure is resolved last and outside capability
  // filtering. Registration rejects this reserved name, so the insertion is an
  // invariant assertion as well as protection against future layer changes.
  // Per scope: a native agent must not find `run_code` in its dispatch table
  // because some other agent in the process presents it.
  let mut transport_failure : String? = None
  if !(self.mode_for(scope?) is Native) {
    match self.require_ptc_transport() {
      Ok(transport) => visible[RUN_CODE_NAME] = transport
      // The failure is NOT swallowed: a mode that presents the transport
      // without one is a configuration the assembly has to reject, and
      // `wire_schemas` is where TS rejects it. See `transport_failure`.
      Err(message) => transport_failure = Some(message)
    }
  }
  {
    visible,
    registrations,
    known_names,
    restrictable_names,
    transport_failure,
  }
}

///|
/// Look up a tool as one scope sees it (scoped shadows global; a
/// restricted-away global reads as absent). Presenters pass the calling agent
/// so the rendered card matches the definition that actually executed.
/// Source: `index.ts:1210` `get`.
///
/// With a step's admitted set the set decides; omit it only to inspect the
/// registered definitions.
pub fn[V] ToolRuntime::get(
  self : ToolRuntime[V],
  name : String,
  scope? : @scope.ScopeKey,
  tool_set? : ResolvedToolSet,
) -> ToolDefinition? {
  match tool_set {
    Some(tool_set) => tool_set.view(scope?).get(name)
    None => self.view(scope?).visible.get(name)
  }
}

///|
/// Read the visible capability definitions, limited to the step's admission
/// when one is given.
/// Source: `index.ts:1305-1307` `definitions`.
pub fn[V] ToolRuntime::definitions(
  self : ToolRuntime[V],
  scope? : @scope.ScopeKey,
  tool_set? : ResolvedToolSet,
) -> Array[ToolDefinition] {
  match tool_set {
    Some(tool_set) => tool_set.view(scope?).values().to_array()
    None => self.view(scope?).visible.values().to_array()
  }
}

///|
/// Resolve conditions once for this step without changing shared
/// registrations. A raised condition publishes no partial selection.
/// Source: `index.ts:264-303` `resolve` (upstream `9d0c97b9d2`).
///
/// Removed registrations cannot be restored by the result: admission is
/// snapshotted here and every later read re-checks that the same registration
/// is still visible.
pub fn[V] ToolRuntime::resolve(
  self : ToolRuntime[V],
  agent : @scope.ScopeKey,
  model_selection : @agent.ModelSelection,
  signal? : @agent.CancelSignal,
) -> Result[ResolvedToolSet, ToolActivationError] {
  let signal = match signal {
    Some(signal) => signal
    None => @agent.CancelSignal::new()
  }
  let context : ToolActivationContext = { agent, model_selection, signal, }
  let view = self.view(scope=agent)
  let admitted : Map[String, ToolDefinition] = Map([])
  let identities : Map[String, Int] = Map([])
  // Snapshot the visible rows before running caller code: a condition must not
  // mutate registrations, and the snapshot makes that contract structurally
  // safe even if one does.
  let rows : Array[(String, ToolDefinition)] = []
  for entry in view.visible {
    rows.push(entry)
  }
  for entry in rows {
    let name = entry.0
    let definition = entry.1
    let registration = view.registrations.get(name)
    let enabled = match registration {
      None => true
      Some(registration) =>
        match registration.when {
          None => true
          Some(when) =>
            when(context) catch {
              error =>
                return Err(tool_activation_error(name, @llm.error_chain(error)))
            }
        }
    }
    if enabled {
      admitted[name] = definition
      match registration {
        Some(registration) => identities[name] = registration.id
        None => ()
      }
    }
  }
  Ok({
    agent,
    admitted,
    identities,
    closed: false,
    current: fn() { self.view(scope=agent) },
  })
}

///|
/// Resolve the definition that MAY EXECUTE for a call, applying the mode
/// collapse at the operation boundary that owns it. The registry view (`get`)
/// is presentation-agnostic; here a MODEL-DIRECT call under `ptc` may only name
/// the reserved `run_code` transport, while a nested sub-dispatch (a `parent`
/// token set) may call any visible tool.
/// Source: `index.ts:1227-1233` `resolveExecution`.
/// With a step's admitted set the set decides; without one, a conditional
/// registration is unavailable, so a call outside a model step cannot run a
/// tool whose availability was never resolved.
pub fn[V] ToolRuntime::resolve_execution(
  self : ToolRuntime[V],
  name : String,
  scope? : @scope.ScopeKey,
  nested : Bool,
  tool_set? : ResolvedToolSet,
) -> ToolDefinition? {
  match tool_set {
    None =>
      match self.view(scope?).registrations.get(name) {
        Some(registration) => if registration.when is Some(_) { return None }
        None => ()
      }
    Some(_) => ()
  }
  let tool = self.get(name, scope?, tool_set?)
  match tool {
    None => None
    Some(tool) =>
      if self.collapses(name, scope?, nested) {
        None
      } else {
        Some(tool)
      }
  }
}

///|
/// Project visible definitions onto the allowlisted model-facing schema fields,
/// excluding execution and presentation callbacks.
/// Source: `index.ts:1240-1242` `schemas`.
pub fn[V] ToolRuntime::schemas(
  self : ToolRuntime[V],
  scope? : @scope.ScopeKey,
  tool_set? : ResolvedToolSet,
) -> Array[@llm.ToolSchema] {
  let schemas : Array[@llm.ToolSchema] = []
  for definition in self.definitions(scope?, tool_set?) {
    schemas.push(project_tool_schema(definition, true))
  }
  schemas
}

///|
/// Project visible callable tools onto the generated PTC mode SDK contract.
/// Source: `index.ts:1245-1256` `sdkSchemas`.
pub fn[V] ToolRuntime::sdk_schemas(
  self : ToolRuntime[V],
  scope? : @scope.ScopeKey,
  tool_set? : ResolvedToolSet,
) -> Array[ToolSdkSchema] {
  let schemas : Array[ToolSdkSchema] = []
  for definition in self.definitions(scope?, tool_set?) {
    if definition.name == RUN_CODE_NAME {
      continue
    }
    let output = match @util.snapshot_json_value(definition.output.schema) {
      Some(output) => output
      // Registration already validated and retained this schema as lossless
      // JSON, so this branch is unreachable — TS marks the same line with a
      // `v8 ignore`.
      None =>
        abort(
          "tool \"" +
          definition.name +
          "\" output schema must be lossless JSON before SDK projection",
        )
    }
    let schema = project_tool_schema(definition, true)
    schemas.push({
      name: schema.name,
      description: schema.description,
      parameters: schema.parameters,
      output,
    })
  }
  schemas
}

///|
/// Classify a pending call through the caller's visible tool definition. Only
/// an exact `true` is parallel; unknown, hidden, undeclared, invalid, or
/// throwing classifiers are exclusive.
/// Source: `index.ts:1282-1291` `executionMode`.
///
/// The TS `try`/`catch` around the classifier has no counterpart: a MoonBit
/// `Bool`-returning closure that raises has no such type, so the fail-closed
/// branches the `catch` covered are the `is_concurrency_safe` call itself.
pub fn[V] ToolRuntime::execution_mode(
  self : ToolRuntime[V],
  exec : ToolExecutionInput,
  tool_set? : ResolvedToolSet,
) -> ToolExecutionMode {
  let nested = !(exec.parent is None)
  let scope = exec.agent
  let tool = self.resolve_execution(exec.name, scope?, nested, tool_set?)
  let resolved = match tool {
    Some(tool) => tool
    None => return Exclusive
  }
  match resolved.is_concurrency_safe {
    None => Exclusive
    // Only an exact `true` opts in; an invalid classifier already fell back to
    // `false` inside `define_tool`.
    Some(classify) =>
      if classify(exec.arguments) {
        Parallel
      } else {
        Exclusive
      }
  }
}

///|
/// Whether the `ptc` mode collapse denies a model-direct call: only the
/// reserved `run_code` transport may be named. Nested sub-dispatches (a
/// `parent` token set) bypass the collapse. One home for the
/// security-relevant predicate, shared by `resolve_execution` and stage 9's
/// execution builder so the two can never drift apart.
///
/// Resolved through `mode_for`, NOT `default_mode`: an agent given `ptc` by an
/// agent preset under a native deployment is the composition
/// `dsh-agent-tool-presentation` exists for, and reading the deployment default
/// would leave exactly that agent uncollapsed — announcing one surface while
/// executing another, which is the bypass this collapse closes.
/// Source: `index.ts:1330-1332` `collapses`.
pub fn[V] ToolRuntime::collapses(
  self : ToolRuntime[V],
  name : String,
  scope? : @scope.ScopeKey,
  nested : Bool,
) -> Bool {
  if nested {
    return false
  }
  self.mode_for(scope?) is Ptc && name != RUN_CODE_NAME
}

///|
/// The reserved `run_code` transport, built on first need.
///
/// It never enters the global layer: per-agent restrictions must not remove it,
/// and a scoped registration must not shadow it. The visibility resolver
/// appends it after resolving the filterable global and scoped capability
/// layers, and only for scopes whose mode actually presents it.
/// Source: `index.ts:924-940` `requirePtcTransport` and `ptc.ts:326-370`'s
/// schema members.
///
/// The description, parameters and output are stage 7's ported schema half;
/// the dispatch bridge behind `execute` is the installed `PtcDispatchSeam`.
/// Without one, the body reports that the bridge is not mounted rather than
/// inventing an outcome — the schema, visibility and prompt halves are exactly
/// what this stage delivers and are complete without it.
fn[V] ToolRuntime::require_ptc_transport(
  self : ToolRuntime[V],
) -> Result[ToolDefinition, String] {
  match self.state.ptc_transport {
    Some(transport) => Ok(transport)
    None =>
      try {
        let peek : () -> PtcRuntimeSeam? = fn() { self.state.ptc_runtime }
        let output = run_code_output(peek)
        let transport : ToolDefinition = {
          name: RUN_CODE_NAME,
          description: run_code_description(peek),
          parameters: run_code_parameters(peek),
          defer_loading: false,
          output: {
            schema: run_code_output_schema(),
            render: output.render,
            presentation_meta: None,
          },
          execute: fn(args, exec) -> Json raise Error {
            match self.state.ptc_dispatch {
              Some(dispatch) => (dispatch.execute)(args, exec)
              None =>
                raise Failure(
                  "dsh-tools: the run_code dispatch bridge is not mounted \u2014 this stage delivers the registry half of the PTC presentation and the bridge arrives with the execution pipeline",
                )
            }
          },
          timeout_ms: None,
          is_concurrency_safe: None,
          present_call: None,
          present_result: None,
          finalize_content: None,
          project_content: None,
        }
        self.state.ptc_transport = Some(transport)
        Ok(transport)
      } catch {
        // A runtime whose language the executor cannot present is exactly the
        // rejection `require_runtime_language` raises. `view` records it on the
        // view it returns and `wire_schemas` reports it as the assembly's
        // failure, which is the boundary TS raises it at. The suberror is
        // matched before the generic chain because `error_chain` knows only
        // `HarnessError` and `Failure` (the port's suberrors carry no base
        // payload; see `execution.mbt`'s `execution_error_message`).
        ToolContextUnavailableError(message) => Err(message)
        error => Err(@llm.error_chain(error))
      }
  }
}
