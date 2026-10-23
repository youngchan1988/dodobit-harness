// Blackbox tests for the durable Tool event vocabulary.
//
// `types.ts` declares two payloads and a module augmentation; there is no spec
// for it in the source tree, so every case here is named with the line of the
// file it comes from. What the two payloads promise is one relation: a settle
// event carries its start event's five fields plus the outcome, so a consumer
// pairs them by `subCallId` and reads the timing off the two events' `time`.

///|
/// One start payload for a nested `run_code` sub-dispatch.
fn start_event() -> @tools.PtcDispatchStartEventData {
  {
    root_call_id: @llm.tool_call_id("c-root"),
    parent_call_id: @llm.tool_call_id("c-parent"),
    sub_call_id: @llm.tool_call_id("c-parent:ptc:0"),
    name: "read_file",
    arguments: jobj({ "path": jstr("/tmp") }),
  }
}

///|
test "the start payload carries the root, parent, and sub-call ids plus the normalized arguments (types.ts:11)" {
  let start = start_event()
  assert_eq(start.root_call_id.value, "c-root")
  assert_eq(start.parent_call_id.value, "c-parent")
  // New sub-calls are numbered in submission order: `<parent>:ptc:<n>`.
  assert_eq(start.sub_call_id.value, "c-parent:ptc:0")
  assert_eq(start.name, "read_file")
  // The arguments are the value dispatched *after* JSON normalization, which is
  // why the append can never fail on payload shape.
  assert_eq(start.arguments, jobj({ "path": jstr("/tmp") }))
}

///|
test "the settle payload is its start payload plus the durable outcome (types.ts:20)" {
  let start = start_event()
  let settle : @tools.PtcDispatchEventData = {
    root_call_id: start.root_call_id,
    parent_call_id: start.parent_call_id,
    sub_call_id: start.sub_call_id,
    name: start.name,
    arguments: start.arguments,
    is_error: true,
    content: [@llm.Text({ text: "boom", })],
    meta: None,
    failure: Some({ name: "HarnessError", code: "ENOSPC", reason: None, }),
  }
  // The pairing half round-trips, which is how a UI matches the two events.
  assert_eq(settle.to_dispatch_start(), start)
  assert_eq(settle.is_error, true)
  assert_eq(
    settle.failure,
    Some({ name: "HarnessError", code: "ENOSPC", reason: None, }),
  )
}

///|
test "a sub-call that settles cleanly carries no failure identity (types.ts:24)" {
  // `error` is optional on the TS payload; a success carries no identity at all.
  let settle : @tools.PtcDispatchEventData = {
    root_call_id: @llm.tool_call_id("c-root"),
    parent_call_id: @llm.tool_call_id("c-parent"),
    sub_call_id: @llm.tool_call_id("c-parent:ptc:1"),
    name: "read_file",
    arguments: jobj({}),
    is_error: false,
    content: [],
    meta: None,
    failure: None,
  }
  assert_eq(settle.failure, None)
  assert_eq(settle.to_dispatch_start().sub_call_id.value, "c-parent:ptc:1")
}
