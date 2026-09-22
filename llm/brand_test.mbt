// Blackbox tests for the ids `brand.ts` owns.
//
// `brand.ts` is a set of branded type declarations with no native spec; each
// case cites the declaration it covers. The brand contract is that minting a
// value never changes it, and that the payload survives comparison and
// serialization.

///|
test "brands a message identifier without changing its value (brand.ts:23)" {
  let id = @llm.message_id("m-1")
  assert_eq(id.value, "m-1")
  assert_true(id == @llm.message_id("m-1"))
  assert_true(id != @llm.message_id("m-2"))
}

///|
test "brands a tool-call id without changing its value (brand.ts:38)" {
  let id = @llm.tool_call_id("call-1")
  assert_eq(id.value, "call-1")
  assert_true(id == @llm.tool_call_id("call-1"))
}

///|
test "brands a provider request id without changing its value (brand.ts:50)" {
  let id = @llm.provider_request_id("req_abc")
  assert_eq(id.value, "req_abc")
  assert_true(id == @llm.provider_request_id("req_abc"))
}

///|
test "brands a streaming attempt id without changing its value (brand.ts:62)" {
  let id = @llm.llm_attempt_id("attempt-0")
  assert_eq(id.value, "attempt-0")
  assert_true(id == @llm.llm_attempt_id("attempt-0"))
}

///|
test "brands a reasoning effort id without changing its value (brand.ts:74)" {
  let id = @llm.reasoning_effort_id("high")
  assert_eq(id.value, "high")
  assert_true(id == @llm.reasoning_effort_id("high"))
}
