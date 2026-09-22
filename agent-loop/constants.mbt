// Shared agent-loop scheduler defaults and the config resolution they feed.
//
// Ported from deepseek-harness `packages/core/agent-loop/src/constants.ts`
// (6 lines) and the `resolveMaxParallelToolCalls` helper at
// `packages/core/agent-loop/src/index.ts:189-196`.
//
// # Deviations from the TS source, all deliberate
//
// **The cap is accepted and then ignored.** `constants.ts:6` declares
// `DEFAULT_MAX_PARALLEL_TOOL_CALLS` as the "default maximum in-flight
// parallel-safe calls per agent step", and `index.ts:191-195` resolves the
// configured value against it. The chain's asynchronous strategy for this port
// is synchronous-first (`tool_calls.mbt` file header), so at most one call is
// ever in flight and the cap bounds nothing observable. The constant and its
// resolver are kept rather than removed because both are named deliverables of
// this stage and because the resolver's rejection surface — a non-integer or
// sub-1 cap is a config error at load, not a silent clamp — is real behaviour
// that a future async scheduler inherits unchanged. What is NOT ported is any
// claim that the cap changes what runs.
//
// **Validation is one function, not two.** TS keeps the schema-level
// `z.number().step(1).min(1)` (`index.ts:314`) beside the defensive
// `resolveMaxParallelToolCalls` (`index.ts:191`) that runs when direct
// construction bypasses the schema. The port has no declarative schema, so the
// resolver is the single boundary; every construction path that owns a cap
// calls it. `z.number().step(1)` accepts `0` and `1.5` as JSON *numbers* and
// rejects them here, which is the same accepted set as TS's two-layer check.

///|
/// Default maximum in-flight parallel-safe calls per agent step.
/// Source: `constants.ts:6` `DEFAULT_MAX_PARALLEL_TOOL_CALLS`.
pub let default_max_parallel_tool_calls : Int = 10

///|
/// Resolve a configured cap, rejecting anything that is not a positive
/// integer. `None` takes the default.
/// Source: `index.ts:191-195` `resolveMaxParallelToolCalls`. The message is
/// the TS message verbatim.
pub fn resolve_max_parallel_tool_calls(value : Int?) -> Result[Int, String] {
  match value {
    None => Ok(default_max_parallel_tool_calls)
    Some(cap) =>
      if cap < 1 {
        Err("maxParallelToolCalls must be a positive integer")
      } else {
        Ok(cap)
      }
  }
}
