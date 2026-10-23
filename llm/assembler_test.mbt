// Blackbox tests for the BlockAssembler.
// Behavior cases mirror:
// - `packages/llm/llm/tests/assembler.spec.ts`
// - `packages/llm/llm/tests/properties.spec.ts` (the message/blocks mirror
//   invariant; the fc.property randomized cases are QuickCheck-style and not
//   ported)

///|
fn text_block(text : String) -> @llm.ContentBlock {
  @llm.Text({ text, })
}

///|
fn reasoning_block(text : String) -> @llm.ContentBlock {
  @llm.Reasoning({ text, })
}

///|
fn tool_call_block(
  id : String,
  name : String,
  arguments : String,
) -> @llm.ContentBlock {
  @llm.ToolCall({ id: @llm.tool_call_id(id), name, arguments, })
}

///|
fn feed(
  assembler : @llm.BlockAssembler,
  chunks : Array[@llm.StreamChunk],
) -> Unit {
  for chunk in chunks {
    assembler.push(chunk)
  }
}

///|
test "assembles interleaved text, reasoning, and tool-call deltas" {
  let assembler = @llm.BlockAssembler::new()
  feed(assembler, [
    @llm.BlockStart(0, @llm.ReasoningT),
    @llm.ReasoningDelta(0, "thinking…"),
    @llm.BlockEnd(0, reasoning_block("thinking…")),
    @llm.BlockStart(1, @llm.TextT),
    @llm.TextDelta(1, "Hello"),
    @llm.TextDelta(1, " world"),
    @llm.BlockStart(2, @llm.ToolCallT),
    @llm.ToolCallDelta(
      2,
      @llm.tool_call_id("call-1"),
      Some("echo"),
      "{\"text\":",
    ),
    @llm.ToolCallDelta(2, @llm.tool_call_id("call-1"), None, "\"hi\"}"),
    @llm.Usage({
      input_tokens: 10,
      output_tokens: 5,
      total_tokens: None,
      cache_read_tokens: None,
      cache_write_tokens: None,
      reasoning_tokens: None,
    }),
    @llm.Finish(@llm.ToolCalls, None),
  ])
  assert_eq(assembler.blocks(), [
    reasoning_block("thinking…"),
    text_block("Hello world"),
    tool_call_block("call-1", "echo", "{\"text\":\"hi\"}"),
  ])
  assert_eq(
    assembler.usage(),
    Some({
      input_tokens: 10,
      output_tokens: 5,
      total_tokens: None,
      cache_read_tokens: None,
      cache_write_tokens: None,
      reasoning_tokens: None,
    }),
  )
  assert_eq(assembler.finish(), @llm.ToolCalls)
  let message = assembler.message(
    id=@llm.message_id("a1"),
    provider="mock",
    model="mock",
  )
  assert_eq(message.role, @llm.Assistant)
  assert_eq(message.source, @llm.Model("mock", "mock", None))
}

///|
/// The `properties.spec.ts:79` invariant: message content mirrors blocks().
test "message content mirrors blocks" {
  let assembler = @llm.BlockAssembler::new()
  feed(assembler, [
    @llm.BlockStart(0, @llm.TextT),
    @llm.TextDelta(0, "Hello"),
    @llm.TextDelta(0, " world"),
    @llm.BlockEnd(0, text_block("Hello world")),
  ])
  let message = assembler.message(
    id=@llm.message_id("a1"),
    provider="mock",
    model="mock",
  )
  assert_eq(message.content, assembler.blocks())
}

///|
test "records the completed block from block-end" {
  let assembler = @llm.BlockAssembler::new()
  feed(assembler, [
    @llm.BlockStart(0, @llm.TextT),
    @llm.TextDelta(0, "hi"),
    @llm.BlockEnd(0, text_block("hi")),
  ])
  assert_eq(assembler.blocks(), [text_block("hi")])
}

///|
test "tolerates deltas without explicit block-start and block-end" {
  let assembler = @llm.BlockAssembler::new()
  assembler.push(@llm.TextDelta(0, "implicit"))
  assert_eq(assembler.blocks(), [text_block("implicit")])
  assert_eq(assembler.finish(), @llm.Stop)
}

///|
test "usage is absent when no usage chunk was received" {
  let assembler = @llm.BlockAssembler::new()
  assembler.push(@llm.TextDelta(0, "no usage"))
  assert_eq(assembler.usage(), None)
}

///|
test "block-start before deltas and block-end over the same index reuse one partial" {
  let assembler = @llm.BlockAssembler::new()
  feed(assembler, [
    @llm.BlockStart(0, @llm.TextT),
    @llm.TextDelta(0, "hi"),
    @llm.BlockEnd(0, text_block("hi")),
  ])
  assert_eq(assembler.blocks(), [text_block("hi")])
}

///|
test "ignores duplicate block-start for the same index" {
  let assembler = @llm.BlockAssembler::new()
  feed(assembler, [
    @llm.BlockStart(0, @llm.TextT),
    @llm.TextDelta(0, "one"),
    @llm.BlockStart(0, @llm.TextT),
    @llm.TextDelta(0, " two"),
    @llm.BlockEnd(0, text_block("one two")),
  ])
  assert_eq(assembler.blocks(), [text_block("one two")])
}

///|
test "ignores tool-call-delta stragglers after block-end" {
  let assembler = @llm.BlockAssembler::new()
  feed(assembler, [
    @llm.BlockStart(0, @llm.ToolCallT),
    @llm.ToolCallDelta(0, @llm.tool_call_id("c1"), Some("echo"), "{}"),
    @llm.BlockEnd(0, tool_call_block("c1", "echo", "{}")),
    // Straggler after block-end: the partial is closed, so this is ignored.
    @llm.ToolCallDelta(0, @llm.tool_call_id("c1"), Some("evil"), "oops"),
  ])
  assert_eq(assembler.blocks(), [tool_call_block("c1", "echo", "{}")])
}

///|
test "assembles tool-call with the generated id fallback when no id was provided" {
  let assembler = @llm.BlockAssembler::new()
  assembler.push(@llm.ToolCallDelta(0, @llm.tool_call_id(""), None, "{}"))
  assert_eq(assembler.blocks(), [tool_call_block("call-0", "", "{}")])
}

///|
test "exposes usage from the usage chunk" {
  let assembler = @llm.BlockAssembler::new()
  assembler.push(@llm.TextDelta(0, "msg"))
  assembler.push(
    @llm.Usage({
      input_tokens: 5,
      output_tokens: 3,
      total_tokens: None,
      cache_read_tokens: None,
      cache_write_tokens: None,
      reasoning_tokens: None,
    }),
  )
  assert_eq(
    assembler.usage(),
    Some({
      input_tokens: 5,
      output_tokens: 3,
      total_tokens: None,
      cache_read_tokens: None,
      cache_write_tokens: None,
      reasoning_tokens: None,
    }),
  )
}

///|
test "prunes per-block replay entries alongside the tool calls a max-tokens finish drops" {
  let assembler = @llm.BlockAssembler::new()
  feed(assembler, [
    @llm.BlockEnd(0, text_block("lead")),
    @llm.BlockEnd(1, tool_call_block("c1", "echo", "{\"text\":")),
    @llm.BlockEnd(2, reasoning_block("tail")),
    @llm.Finish(
      @llm.MaxTokens,
      Some({
        response: "{\"responseId\":\"resp-1\"}",
        blocks: Some(["meta-0", "meta-1", "meta-2"]),
      }),
    ),
  ])
  assert_eq(assembler.blocks(), [text_block("lead"), reasoning_block("tail")])
  assert_eq(
    assembler.replay_state(),
    Some({
      response: "{\"responseId\":\"resp-1\"}",
      blocks: Some(["meta-0", "meta-2"]),
    }),
  )
}

///|
test "omits replay metadata whose per-block entries misalign with the emitted blocks" {
  let assembler = @llm.BlockAssembler::new()
  feed(assembler, [
    @llm.BlockEnd(0, text_block("one")),
    @llm.BlockEnd(1, text_block("two")),
    @llm.Finish(
      @llm.Stop,
      Some({
        response: "{\"responseId\":\"resp-1\"}",
        blocks: Some(["meta-0"]),
      }),
    ),
  ])
  assert_eq(assembler.blocks().length(), 2)
  assert_eq(assembler.replay_state(), None)
}

///|
test "passes replay metadata through unchanged when assembly drops nothing" {
  let replay : @llm.ReplayEnvelope = {
    response: "{\"responseId\":\"resp-1\"}",
    blocks: Some(["meta-0", "meta-1"]),
  }
  let assembler = @llm.BlockAssembler::new()
  feed(assembler, [
    @llm.BlockEnd(0, text_block("lead")),
    @llm.BlockEnd(1, tool_call_block("c1", "echo", "{}")),
    @llm.Finish(@llm.ToolCalls, Some(replay)),
  ])
  assert_eq(assembler.replay_state(), Some(replay))
}

///|
test "keeps a max-tokens replay state with no per-block entries across a tool-call drop" {
  let replay : @llm.ReplayEnvelope = {
    response: "{\"responseId\":\"resp-1\"}",
    blocks: None,
  }
  let assembler = @llm.BlockAssembler::new()
  feed(assembler, [
    @llm.BlockEnd(0, text_block("lead")),
    @llm.BlockEnd(1, tool_call_block("c1", "echo", "{\"text\":")),
    @llm.Finish(@llm.MaxTokens, Some(replay)),
  ])
  assert_eq(assembler.blocks(), [text_block("lead")])
  assert_eq(assembler.replay_state(), Some(replay))
}

///|
test "keeps a text-only max-tokens response and its replay metadata intact" {
  let replay : @llm.ReplayEnvelope = {
    response: "{\"responseId\":\"resp-1\"}",
    blocks: Some(["meta-0"]),
  }
  let assembler = @llm.BlockAssembler::new()
  feed(assembler, [
    @llm.BlockEnd(0, text_block("lead")),
    @llm.Finish(@llm.MaxTokens, Some(replay)),
  ])
  assert_eq(assembler.blocks(), [text_block("lead")])
  assert_eq(assembler.replay_state(), Some(replay))
}

///|
test "first block-end wins: a duplicate block-end for a closed index is ignored" {
  let assembler = @llm.BlockAssembler::new()
  feed(assembler, [
    @llm.BlockEnd(0, reasoning_block("first")),
    @llm.BlockEnd(0, text_block("second")),
  ])
  assert_eq(assembler.blocks(), [reasoning_block("first")])
}

///|
test "interrupted blocks keep closed and open text and reasoning blocks with streamed content, in order" {
  let assembler = @llm.BlockAssembler::new()
  feed(assembler, [
    @llm.BlockStart(0, @llm.ReasoningT),
    @llm.ReasoningDelta(0, "planning"),
    @llm.BlockEnd(0, reasoning_block("planning")),
    @llm.BlockStart(1, @llm.TextT),
    @llm.TextDelta(1, "half an answer"),
  ])
  assert_eq(assembler.interrupted_blocks(), [
    reasoning_block("planning"),
    text_block("half an answer"),
  ])
}

///|
test "interrupted blocks drop tool calls whether open or closed" {
  let assembler = @llm.BlockAssembler::new()
  feed(assembler, [
    @llm.BlockStart(0, @llm.TextT),
    @llm.TextDelta(0, "calling"),
    @llm.BlockEnd(0, text_block("calling")),
    @llm.BlockStart(1, @llm.ToolCallT),
    @llm.ToolCallDelta(1, @llm.tool_call_id("c1"), Some("read"), "{\"a\":1}"),
    @llm.BlockEnd(1, tool_call_block("c1", "read", "{\"a\":1}")),
    @llm.BlockStart(2, @llm.ToolCallT),
    @llm.ToolCallDelta(2, @llm.tool_call_id("c2"), Some("read"), "{\"pa"),
  ])
  assert_eq(assembler.interrupted_blocks(), [text_block("calling")])
}

///|
test "interrupted blocks drop empty and whitespace-only text and reasoning blocks" {
  let assembler = @llm.BlockAssembler::new()
  feed(assembler, [
    @llm.BlockStart(0, @llm.TextT),
    @llm.TextDelta(0, "  \n"),
    @llm.BlockStart(1, @llm.ReasoningT),
  ])
  assert_eq(assembler.interrupted_blocks(), [])
}
