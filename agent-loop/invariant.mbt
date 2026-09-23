// Package-owned request-reconstruction invariant for loop-built LLM calls.
//
// Ported from deepseek-harness
// `packages/core/agent-loop/src/invariant.ts` (65 lines) and its spec
// `packages/core/agent-loop/tests/invariant.spec.ts`.
//
// # What is ported, and what is not
//
// The TS module is a **Cordis companion plugin**: `install` (`:19-55`) is an
// `InvariantInstaller` that prepends a `global` `llm/stream` listener, and
// `apply` (`:62-63`) registers it through `ctx.invariants`. The `invariants`
// service belongs to `@deepseek-ai/dsh-invariants`, which is in no stage of
// this chain — the stage's exclusion list names `src/invariant.ts` for exactly
// this reason. **The service plumbing is therefore not ported**: there is no
// `apply`, no `install`, no `inject`, and no `name` export, because there is no
// registry to install into and no `llm/stream` waterfall to prepend to (the
// LLM runtime is a host-supplied seam here — `agent-loop/agent.mbt` header).
//
// **The checks themselves are ported**, as the pure function
// `check_loop_request`, because they are the module's actual content. Keeping
// them as a function over `(session, request)` is the honest port of a listener
// that reads exactly those two things — the session log and the request about
// to be dispatched.
//
// Naming the suites: `tool-order.spec.ts` is the one included suite that
// asserts through this pair (its cases read the logged `request/header` and the
// dispatched request back). `request-freeze.spec.ts` and
// `request-reconstruction.spec.ts` assert neighbouring properties, and neither
// is ported — they are in the stage's not-ported inventory, because their
// subject is the adapter/`PreparedLlmCall` surface (`agent.ts:391`, `:542`) and
// the `Object.freeze` discipline `check_loop_request`'s dropped arms describe
// below.
//
// # The dropped checks, one by one
//
// - `isAgentLoopRequest(options)` (`:21`) and `markAgentLoopRequest` (`:6` of
//   the llm import). The marker is a property stamped onto the request object
//   so the runtime can recognise a loop-built one; the port's `LoopRequest` is
//   a struct that only the loop constructs, so *every* value reaching
//   `check_loop_request` is loop-built and the marker has nothing to filter.
//   The "skips requests outside the loop contract" cases
//   (`invariant.spec.ts:91-104`) are that filter, and they have no subject
//   here.
// - `Object.isFrozen(options)` / `Object.isFrozen(options.messages)`
//   (`:22`, `:30`) and the `request must be frozen` refusal. MoonBit has no
//   object freezing and no aliasing to freeze against — a struct assignment
//   copies and `Array` is the only shared container, whose mutability is a
//   property of the array rather than of the dispatch. `request-freeze.spec.ts`
//   asserts the same ground from the loop side and is *not* ported for the same
//   reason; it is in the stage's not-ported inventory.
// - `options.sessionId === undefined` / `ctx.sessions.get(options.sessionId)`
//   (`:23-27`) and the `must carry a session id` / `must carry a live session
//   id` refusals. The port's `LoopRequest` carries no session id at all: TS's
//   request literal sets one at `agent.ts:616`, and the port drops it
//   (`agent.mbt` header states the drop), supplying the session as this
//   function's first argument instead — so both refusals are unrepresentable,
//   not skipped.
// - `options.system === undefined` (`:47`): the port's `LoopRequest` has no
//   `system` field at all, which is the same fact stated by construction.
//
// # The messages a session is being compared against
//
// `session.deriveMessages()` is the durable derivation and may refuse, so
// `check_loop_request` carries `raise`; the caller decides what a refused
// derivation means. Every *verdict* is an `Err(String)` whose text is the TS
// `fail(...)` message verbatim, so a host can log it the way the TS registry
// does.

///|
/// Check one loop-built request against the session log it was derived from.
///
/// The checks run in the TS order (`invariant.ts:22-53`): a step must have
/// opened, the log must carry a folded header, the messages must equal the
/// durable derivation, and the request envelope must equal the folded header's
/// config and tools.
///
/// @param session - the live session the request was built from.
/// @param request - the loop-built request about to be dispatched.
/// @returns `Ok(())` when every check passes, or the first refusal's message.
/// Source: `invariant.ts:19-57` `install`.
pub fn check_loop_request(
  session : @session.Session,
  request : LoopRequest,
) -> Result[Unit, String] raise {
  let events = session.snapshot_events()
  // `:33-35` — "a loop-built request with no step/start in its session log".
  // The TS `events.some(...)` is this scan; it runs before the fold because the
  // fold's `undefined` would otherwise be ambiguous between the two refusals.
  let has_step_start = {
    let mut found = false
    for event in events {
      if event.event_type() == "step/start" {
        found = true
      }
    }
    found
  }
  if !has_step_start {
    return Err("a loop-built request with no step/start in its session log")
  }
  let header = match @session.fold_request_header(events) {
    Some(header) => header
    None =>
      return Err(
        "a loop-built request with no request/header event in its session log",
      )
  }
  // `:40-43` — the durable derivation is the authority; a request that carries
  // an unlogged prefix (or drops a logged event) has desynced from the log.
  let expected = session.derive_messages()
  if request.messages != expected {
    return Err(
      "llm request for session \"" +
      session.id().value +
      "\" diverges from the dispatch-time durable derivation (log-reconstruction desync)",
    )
  }
  // `:45-53` — the system prompt travels inside `messages` as surface node 0,
  // never as a separate envelope field; `stop` and `tools` are compared as
  // whole arrays because that is what the TS `JSON.stringify` comparison does.
  let request_tools = match request.tools {
    Some(tools) => tools
    None => []
  }
  let header_tools = match header.tools {
    Some(tools) => tools
    None => []
  }
  // `ToolSchema` has no `Eq` (`tools/…` declares it as a record of `Json`), so
  // the array comparison is the same one `EpochHeader`'s own equality performs
  // (`session/types.mbt:403-411`).
  let tools_match = {
    let mut match_found = request_tools.length() == header_tools.length()
    if match_found {
      for index, tool in request_tools {
        if !@session.same_tool_schema(tool, header_tools[index]) {
          match_found = false
        }
      }
    }
    match_found
  }
  let header_matches = request.model == header.config.model &&
    request.temperature == header.config.temperature &&
    request.max_tokens == header.config.max_tokens &&
    request.stop == header.config.stop &&
    tools_match
  if !header_matches {
    return Err(
      "llm request for session \"" +
      session.id().value +
      "\" diverges from the folded request header",
    )
  }
  Ok(())
}
