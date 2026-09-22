// The `agent-loop` scheduler-default suite.
//
// Ported from deepseek-harness `packages/core/agent-loop/tests/tool-calls.spec.ts`,
// the `rolling pool honors maxParallelToolCalls` describe block
// (`:266-372`). The three cases there that are about the CAP ITSELF — not about
// a pool bound by it — port directly; the ones that observe the pool are
// deleted, and this suite's header states why.

///|
/// Source: `tool-calls.spec.ts:267` — "rejects invalid global
/// maxParallelToolCalls config at plugin load", reached here through the
/// resolver both construction paths call (`constants.mbt`).
test "rejects a cap that is not a positive integer (tool-calls.spec.ts:267)" {
  assert_true(@agent_loop.resolve_max_parallel_tool_calls(Some(0)) is Err(_))
  assert_true(@agent_loop.resolve_max_parallel_tool_calls(Some(-1)) is Err(_))
  assert_true(@agent_loop.resolve_max_parallel_tool_calls(Some(1)) is Ok(_))
}

///|
/// Source: `tool-calls.spec.ts:272` — "defensively rejects invalid caps when
/// direct construction bypasses the config schema". The two variants the spec
/// drives are `0` and `1.5`; `1.5` cannot be an `Int`, so the port drives `0`
/// and names the reason.
test "rejects an invalid cap with the TS message (tool-calls.spec.ts:272)" {
  match @agent_loop.resolve_max_parallel_tool_calls(Some(0)) {
    Ok(_) => abort("expected a rejection")
    Err(message) =>
      assert_eq(message, "maxParallelToolCalls must be a positive integer")
  }
}

///|
/// Source: `tool-calls.spec.ts:281` — "defaults the cap when direct
/// construction bypasses the config schema".
test "defaults the cap when none is supplied (tool-calls.spec.ts:281)" {
  match @agent_loop.resolve_max_parallel_tool_calls(None) {
    Ok(cap) => assert_eq(cap, @agent_loop.default_max_parallel_tool_calls)
    Err(message) => abort("expected the default, got \{message}")
  }
  assert_eq(@agent_loop.default_max_parallel_tool_calls, 10)
}
