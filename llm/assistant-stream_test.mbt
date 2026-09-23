// Blackbox tests for the compact assistant-stream records and readers.
// Behavior cases mirror `packages/llm/llm/tests/assistant-stream.spec.ts`.

///|
fn usage_of(input : Int, output : Int) -> @llm.TokenUsage {
  {
    input_tokens: input,
    output_tokens: output,
    total_tokens: None,
    cache_read_tokens: None,
    cache_write_tokens: None,
    reasoning_tokens: None,
  }
}

///|
fn timed(time : Int64, chunk : @llm.StreamChunk) -> @llm.TimedStreamChunk {
  { time, chunk, }
}

///|
fn feed_timed(
  accumulator : @llm.AssistantStreamAccumulator,
  time : Int64,
  chunk : @llm.StreamChunk,
) -> Unit {
  let _ = accumulator.push({ time, chunk, })
}

///|
fn text_record(
  time0 : Int64,
  index : Int,
  dt : Array[Int64],
  texts : Array[String],
) -> @llm.AssistantStreamRecord {
  @llm.Run(@llm.TextRun(time0, index, dt, texts))
}

///|
fn reasoning_record(
  time0 : Int64,
  index : Int,
  dt : Array[Int64],
  texts : Array[String],
) -> @llm.AssistantStreamRecord {
  @llm.Run(@llm.ReasoningRun(time0, index, dt, texts))
}

///|
fn tool_record(
  time0 : Int64,
  index : Int,
  dt : Array[Int64],
  id : String,
  name : String?,
  args : Array[String],
) -> @llm.AssistantStreamRecord {
  @llm.Run(
    @llm.ToolCallRun(time0, index, dt, @llm.tool_call_id(id), name, args),
  )
}

///|
fn raw_record(
  time : Int64,
  chunk : @llm.StreamChunk,
) -> @llm.AssistantStreamRecord {
  @llm.Chunk(time, chunk)
}

///|
/// Copy the first `n` records into a fresh array.
fn head(
  records : Array[@llm.AssistantStreamRecord],
  n : Int,
) -> Array[@llm.AssistantStreamRecord] {
  let out : Array[@llm.AssistantStreamRecord] = []
  for i in 0..<n {
    out.push(records[i])
  }
  out
}

///|
test "keeps delta boundaries and timestamps while compacting one attempt" {
  let accumulator = @llm.AssistantStreamAccumulator::new()
  feed_timed(accumulator, 1000, @llm.TextDelta(0, "hel"))
  feed_timed(accumulator, 1006, @llm.TextDelta(0, "lo"))
  feed_timed(
    accumulator,
    1008,
    @llm.ToolCallDelta(1, @llm.tool_call_id("call-1"), Some("run_code"), "{"),
  )
  feed_timed(
    accumulator,
    1011,
    @llm.ToolCallDelta(1, @llm.tool_call_id("call-1"), Some("run_code"), "}"),
  )
  feed_timed(accumulator, 1020, @llm.Finish(@llm.Stop, None))
  assert_eq(accumulator.snapshot(), [
    text_record(1000, 0, [6], ["hel", "lo"]),
    tool_record(1008, 1, [3], "call-1", Some("run_code"), ["{", "}"]),
    raw_record(1020, @llm.Finish(@llm.Stop, None)),
  ])
  assert_eq(@llm.expand_assistant_stream(accumulator.snapshot()), [
    timed(1000, @llm.TextDelta(0, "hel")),
    timed(1006, @llm.TextDelta(0, "lo")),
    timed(
      1008,
      @llm.ToolCallDelta(1, @llm.tool_call_id("call-1"), Some("run_code"), "{"),
    ),
    timed(
      1011,
      @llm.ToolCallDelta(1, @llm.tool_call_id("call-1"), Some("run_code"), "}"),
    ),
    timed(1020, @llm.Finish(@llm.Stop, None)),
  ])
}

///|
test "snapshots each admitted chunk once and detaches earlier compact views" {
  let accumulator = @llm.AssistantStreamAccumulator::new()
  feed_timed(accumulator, 10, @llm.TextDelta(0, "a"))
  feed_timed(accumulator, 11, @llm.Usage(usage_of(3, 2)))
  let first = accumulator.snapshot()
  feed_timed(accumulator, 12, @llm.TextDelta(0, "b"))
  let second = accumulator.snapshot()
  assert_eq(@llm.expand_assistant_stream(first), [
    timed(10, @llm.TextDelta(0, "a")),
    timed(11, @llm.Usage(usage_of(3, 2))),
  ])
  assert_eq(@llm.expand_assistant_stream(second).length(), 3)
}

///|
test "keeps incompatible delta runs separate and expands reasoning and nameless tool calls" {
  let accumulator = @llm.AssistantStreamAccumulator::new()
  feed_timed(accumulator, 1, @llm.ReasoningDelta(0, "r1"))
  feed_timed(accumulator, 2, @llm.ReasoningDelta(0, "r2"))
  feed_timed(accumulator, 3, @llm.TextDelta(0, "a"))
  feed_timed(accumulator, 4, @llm.TextDelta(1, "b"))
  feed_timed(
    accumulator,
    5,
    @llm.ToolCallDelta(0, @llm.tool_call_id("one"), None, "{"),
  )
  feed_timed(
    accumulator,
    6,
    @llm.ToolCallDelta(0, @llm.tool_call_id("one"), None, "}"),
  )
  // A name appearing after a nameless run opens a new run.
  feed_timed(
    accumulator,
    7,
    @llm.ToolCallDelta(0, @llm.tool_call_id("one"), Some("read"), ""),
  )
  feed_timed(
    accumulator,
    8,
    @llm.ToolCallDelta(1, @llm.tool_call_id("two"), Some("read"), "x"),
  )
  // A 4e9 gap is a safe integer and round-trips, so TS `safeGap` packs it;
  // expansion is lossless, so the raw chunks below come back unchanged either
  // way. The packing decision itself is pinned in
  // "packs a gap only when it round-trips as a safe integer" below.
  feed_timed(accumulator, 2000000000, @llm.TextDelta(1, "far"))
  feed_timed(accumulator, -2000000000, @llm.TextDelta(1, "apart"))
  assert_eq(@llm.expand_assistant_stream(accumulator.snapshot()), [
    timed(1, @llm.ReasoningDelta(0, "r1")),
    timed(2, @llm.ReasoningDelta(0, "r2")),
    timed(3, @llm.TextDelta(0, "a")),
    timed(4, @llm.TextDelta(1, "b")),
    timed(5, @llm.ToolCallDelta(0, @llm.tool_call_id("one"), None, "{")),
    timed(6, @llm.ToolCallDelta(0, @llm.tool_call_id("one"), None, "}")),
    timed(7, @llm.ToolCallDelta(0, @llm.tool_call_id("one"), Some("read"), "")),
    timed(8, @llm.ToolCallDelta(1, @llm.tool_call_id("two"), Some("read"), "x")),
    timed(2000000000, @llm.TextDelta(1, "far")),
    timed(-2000000000, @llm.TextDelta(1, "apart")),
  ])
}

///|
test "keeps an empty-id tool-call delta and an empty-name delta as raw chunks" {
  let accumulator = @llm.AssistantStreamAccumulator::new()
  feed_timed(
    accumulator,
    1,
    @llm.ToolCallDelta(0, @llm.tool_call_id(""), None, ""),
  )
  feed_timed(
    accumulator,
    2,
    @llm.ToolCallDelta(0, @llm.tool_call_id("call"), Some(""), ""),
  )
  feed_timed(accumulator, 3, @llm.TextDelta(1, " "))
  feed_timed(accumulator, 4, @llm.TextDelta(1, "raw"))
  assert_eq(
    @llm.assistant_stream_first_token_time(accumulator.snapshot()),
    Some(2),
  )
  assert_eq(@llm.join_assistant_stream_text(accumulator.snapshot()), " raw")
}

///|
test "recognizes the first token as a non-empty fragment or a name-bearing tool-call delta" {
  assert_true(@llm.is_token_delta(@llm.TextDelta(0, " ")))
  assert_false(@llm.is_token_delta(@llm.TextDelta(0, "")))
  assert_true(@llm.is_token_delta(@llm.ReasoningDelta(0, "r")))
  assert_false(@llm.is_token_delta(@llm.ReasoningDelta(0, "")))
  assert_true(
    @llm.is_token_delta(
      @llm.ToolCallDelta(0, @llm.tool_call_id("c"), None, "{"),
    ),
  )
  assert_false(
    @llm.is_token_delta(@llm.ToolCallDelta(0, @llm.tool_call_id("c"), None, "")),
  )
  assert_true(
    @llm.is_token_delta(
      @llm.ToolCallDelta(0, @llm.tool_call_id("c"), Some("read"), ""),
    ),
  )
  assert_true(
    @llm.is_token_delta(
      @llm.ToolCallDelta(0, @llm.tool_call_id("c"), Some(""), ""),
    ),
  )
  assert_false(@llm.is_token_delta(@llm.BlockStart(0, @llm.TextT)))
  assert_false(@llm.is_token_delta(@llm.BlockEnd(0, @llm.Text({ text: "x", }))))
  assert_false(@llm.is_token_delta(@llm.Usage(usage_of(1, 1))))
  assert_false(@llm.is_token_delta(@llm.Finish(@llm.Stop, None)))
}

///|
test "classifies reader-visible chunks by non-whitespace text and non-tool-call block kinds" {
  assert_false(@llm.is_visible_chunk(@llm.TextDelta(0, " \t\n")))
  assert_true(@llm.is_visible_chunk(@llm.TextDelta(0, " x")))
  assert_false(@llm.is_visible_chunk(@llm.ReasoningDelta(0, "\u{00A0}")))
  assert_true(@llm.is_visible_chunk(@llm.ReasoningDelta(0, "r")))
  assert_false(@llm.is_visible_chunk(@llm.BlockStart(0, @llm.TextT)))
  assert_false(@llm.is_visible_chunk(@llm.BlockStart(0, @llm.ReasoningT)))
  assert_false(@llm.is_visible_chunk(@llm.BlockStart(0, @llm.ToolCallT)))
  assert_true(@llm.is_visible_chunk(@llm.BlockStart(0, @llm.ImageT)))
  assert_false(
    @llm.is_visible_chunk(@llm.BlockEnd(0, @llm.Text({ text: "  ", }))),
  )
  assert_true(
    @llm.is_visible_chunk(@llm.BlockEnd(0, @llm.Reasoning({ text: "why", }))),
  )
  assert_false(
    @llm.is_visible_chunk(
      @llm.BlockEnd(
        0,
        @llm.ToolCall({
          id: @llm.tool_call_id("c"),
          name: "read",
          arguments: "{}",
        }),
      ),
    ),
  )
  assert_false(
    @llm.is_visible_chunk(
      @llm.ToolCallDelta(0, @llm.tool_call_id("c"), Some("read"), "{}"),
    ),
  )
  assert_false(@llm.is_visible_chunk(@llm.Usage(usage_of(1, 1))))
  assert_false(@llm.is_visible_chunk(@llm.Finish(@llm.Stop, None)))
}

///|
test "counts visible text only from text deltas and completed text blocks" {
  assert_true(@llm.chunk_has_visible_text(@llm.TextDelta(0, "a")))
  assert_false(@llm.chunk_has_visible_text(@llm.TextDelta(0, "\r\n")))
  assert_false(@llm.chunk_has_visible_text(@llm.ReasoningDelta(0, "a")))
  assert_true(
    @llm.chunk_has_visible_text(@llm.BlockEnd(0, @llm.Text({ text: " a ", }))),
  )
  assert_false(
    @llm.chunk_has_visible_text(@llm.BlockEnd(0, @llm.Text({ text: " ", }))),
  )
  assert_false(
    @llm.chunk_has_visible_text(
      @llm.BlockEnd(0, @llm.Reasoning({ text: "a", })),
    ),
  )
  assert_false(@llm.chunk_has_visible_text(@llm.BlockStart(0, @llm.TextT)))
  assert_false(@llm.chunk_has_visible_text(@llm.Finish(@llm.Stop, None)))
}

///|
test "reconstructs the first token member time from time0 and the preceding gaps" {
  assert_eq(
    @llm.run_first_token_time(
      @llm.TextRun(1000, 0, [5, -3, 10], ["", "", "x", "y"]),
    ),
    Some(1002),
  )
  assert_eq(
    @llm.run_first_token_time(@llm.TextRun(1000, 0, [5], ["a", "b"])),
    Some(1000),
  )
  assert_eq(
    @llm.run_first_token_time(@llm.ReasoningRun(7, 0, [1, 1], ["", "", ""])),
    None,
  )
  assert_eq(
    @llm.run_first_token_time(
      @llm.ToolCallRun(50, 0, [2, 2], @llm.tool_call_id("c"), None, [
        "", "", "{",
      ]),
    ),
    Some(54),
  )
  assert_eq(
    @llm.run_first_token_time(
      @llm.ToolCallRun(50, 0, [2], @llm.tool_call_id("c"), None, ["", ""]),
    ),
    None,
  )
  assert_eq(
    @llm.run_first_token_time(
      @llm.ToolCallRun(50, 0, [2], @llm.tool_call_id("c"), Some("read"), [
        "", "",
      ]),
    ),
    Some(50),
  )
}

///|
test "reconstructs the first visible member time from non-whitespace fragments only" {
  assert_eq(
    @llm.run_first_visible_time(
      @llm.TextRun(1000, 0, [5, 1, 1], ["", "   ", "\t", "answer"]),
    ),
    Some(1007),
  )
  assert_eq(
    @llm.run_first_visible_time(@llm.ReasoningRun(20, 0, [3], [" ", "think"])),
    Some(23),
  )
  assert_eq(
    @llm.run_first_visible_time(@llm.TextRun(20, 0, [3], [" ", "\n"])),
    None,
  )
  assert_eq(
    @llm.run_first_visible_time(
      @llm.ToolCallRun(20, 0, [3], @llm.tool_call_id("c"), Some("read"), [
        "{\"x\":", "1}",
      ]),
    ),
    None,
  )
}

///|
test "answers first token, visibility, text, and usage questions from records" {
  let usage = usage_of(10, 4)
  let later_usage = usage_of(10, 9)
  let stream = [
    raw_record(100, @llm.BlockStart(0, @llm.ReasoningT)),
    reasoning_record(101, 0, [2, 2], ["", " ", "think"]),
    raw_record(106, @llm.BlockEnd(0, @llm.Reasoning({ text: " think", }))),
    raw_record(107, @llm.BlockStart(1, @llm.TextT)),
    text_record(108, 1, [1, 1], ["\n", "ans", "wer"]),
    raw_record(111, @llm.BlockEnd(1, @llm.Text({ text: "\nanswer", }))),
    raw_record(112, @llm.Usage(usage)),
    raw_record(113, @llm.Usage(later_usage)),
    raw_record(114, @llm.Finish(@llm.Stop, None)),
  ]
  assert_eq(@llm.assistant_stream_first_token_time(stream), Some(103))
  assert_true(@llm.assistant_stream_has_visible_content(stream))
  assert_true(@llm.assistant_stream_has_visible_text(stream))
  // The last usage raw record is the later usage.
  match @llm.last_assistant_stream_chunk(stream, @llm.UsageT) {
    Some(@llm.Usage(u)) => assert_eq(u, later_usage)
    _ => fail("expected the final usage raw record")
  }
  assert_eq(
    @llm.last_assistant_stream_chunk(stream, @llm.FinishT),
    Some(@llm.Finish(@llm.Stop, None)),
  )
  assert_eq(
    @llm.last_assistant_stream_chunk(stream, @llm.BlockStartT),
    Some(@llm.BlockStart(1, @llm.TextT)),
  )
  // Both block-ends and both usages are retrievable in stream order.
  let block_ends = @llm.assistant_stream_chunks(stream, @llm.BlockEndT)
  assert_eq(block_ends.length(), 2)
  assert_eq(@llm.assistant_stream_chunks(stream, @llm.UsageT).length(), 2)
  assert_eq(@llm.join_assistant_stream_text(stream), "\nanswer")
}

///|
test "reads the final usage and finish records from the compact stream" {
  let stream = [
    raw_record(112, @llm.Usage(usage_of(10, 4))),
    raw_record(113, @llm.Usage(usage_of(10, 9))),
    raw_record(114, @llm.Finish(@llm.Stop, None)),
  ]
  assert_eq(@llm.assistant_stream_chunks(stream, @llm.UsageT).length(), 2)
  assert_eq(
    @llm.last_assistant_stream_chunk(stream, @llm.FinishT),
    Some(@llm.Finish(@llm.Stop, None)),
  )
  assert_eq(@llm.last_assistant_stream_chunk(stream, @llm.BlockEndT), None)
  assert_eq(@llm.assistant_stream_chunks(stream, @llm.BlockStartT), [])
}

///|
test "reports absence on empty, whitespace-only, and tool-call-only streams" {
  let silent = [
    raw_record(1, @llm.BlockStart(0, @llm.ToolCallT)),
    tool_record(2, 0, [1], "call", Some("read"), ["", ""]),
    raw_record(
      4,
      @llm.BlockEnd(
        0,
        @llm.ToolCall({
          id: @llm.tool_call_id("call"),
          name: "read",
          arguments: "",
        }),
      ),
    ),
    text_record(5, 1, [1], [" ", "\t"]),
    reasoning_record(7, 2, [], ["  "]),
    raw_record(8, @llm.BlockEnd(1, @llm.Text({ text: " \t", }))),
  ]
  assert_eq(@llm.assistant_stream_first_token_time([]), None)
  assert_eq(@llm.assistant_stream_first_token_time(silent), Some(2))
  assert_false(@llm.assistant_stream_has_visible_content([]))
  assert_false(@llm.assistant_stream_has_visible_content(silent))
  assert_false(@llm.assistant_stream_has_visible_text([]))
  assert_false(@llm.assistant_stream_has_visible_text(silent))
  assert_eq(@llm.last_assistant_stream_chunk([], @llm.UsageT), None)
  assert_eq(@llm.assistant_stream_chunks(silent, @llm.UsageT), [])
  assert_eq(@llm.join_assistant_stream_text(silent), " \t")
  assert_eq(@llm.join_assistant_stream_text([]), "")
}

///|
test "reads raw text deltas and empty-argument tool-call deltas the accumulator kept as chunks" {
  let degenerate = [
    raw_record(1, @llm.ToolCallDelta(0, @llm.tool_call_id(""), None, "")),
    raw_record(
      2,
      @llm.ToolCallDelta(0, @llm.tool_call_id("call"), Some(""), ""),
    ),
    raw_record(3, @llm.TextDelta(1, " ")),
    raw_record(4, @llm.TextDelta(1, "raw")),
  ]
  assert_eq(@llm.assistant_stream_first_token_time(degenerate), Some(2))
  assert_true(@llm.assistant_stream_has_visible_content(degenerate))
  assert_false(@llm.assistant_stream_has_visible_content(head(degenerate, 3)))
  assert_true(@llm.assistant_stream_has_visible_text(degenerate))
  assert_false(@llm.assistant_stream_has_visible_text(head(degenerate, 3)))
  assert_eq(@llm.join_assistant_stream_text(degenerate), " raw")
}

///|
test "stops at the first qualifying record" {
  assert_eq(
    @llm.assistant_stream_first_token_time([text_record(5, 0, [], ["x"])]),
    Some(5),
  )
  assert_true(
    @llm.assistant_stream_has_visible_content([
      raw_record(1, @llm.BlockStart(0, @llm.ImageT)),
    ]),
  )
  assert_true(
    @llm.assistant_stream_has_visible_content([
      reasoning_record(1, 0, [], ["r"]),
    ]),
  )
  assert_true(
    @llm.assistant_stream_has_visible_text([text_record(1, 0, [], ["t"])]),
  )
  assert_true(
    @llm.assistant_stream_has_visible_text([
      raw_record(1, @llm.BlockEnd(0, @llm.Text({ text: "t", }))),
    ]),
  )
  assert_eq(
    @llm.last_assistant_stream_chunk(
      [raw_record(9, @llm.Finish(@llm.Stop, None))],
      @llm.BlockEndT,
    ),
    None,
  )
  assert_eq(
    @llm.last_assistant_stream_chunk(
      [raw_record(9, @llm.Finish(@llm.Stop, None))],
      @llm.FinishT,
    ),
    Some(@llm.Finish(@llm.Stop, None)),
  )
}

///|
test "assembles the same blocks, usage, finish, and replay state as the expanded members" {
  let accumulator = @llm.AssistantStreamAccumulator::new()
  let chunks = [
    @llm.BlockStart(0, @llm.ReasoningT),
    @llm.ReasoningDelta(0, "th"),
    @llm.ReasoningDelta(0, "ink"),
    @llm.BlockEnd(0, @llm.Reasoning({ text: "think", })),
    @llm.TextDelta(1, "an"),
    @llm.TextDelta(1, "swer"),
    @llm.ToolCallDelta(2, @llm.tool_call_id("call-1"), Some("read"), ""),
    @llm.ToolCallDelta(2, @llm.tool_call_id("call-1"), None, "{\"path\":"),
    @llm.ToolCallDelta(2, @llm.tool_call_id("call-1"), None, "\"a\"}"),
    @llm.ToolCallDelta(3, @llm.tool_call_id(""), None, "{}"),
    @llm.Usage(usage_of(3, 2)),
    @llm.Finish(
      @llm.ToolCalls,
      Some({ response: "{\"id\":\"r\"}", blocks: None, }),
    ),
  ]
  for index, chunk in chunks {
    feed_timed(accumulator, (1000 + index).to_int64(), chunk)
  }
  let stream = accumulator.snapshot()
  let expanded_assembler = @llm.BlockAssembler::new()
  for timed_chunk in @llm.expand_assistant_stream(stream) {
    expanded_assembler.push(timed_chunk.chunk)
  }
  let assembled = @llm.assemble_assistant_stream(
    stream,
    @llm.BlockAssembler::new(),
  )
  assert_eq(assembled.blocks(), expanded_assembler.blocks())
  assert_eq(assembled.blocks().length(), 4)
  assert_eq(assembled.usage(), Some(usage_of(3, 2)))
  assert_eq(assembled.finish(), @llm.ToolCalls)
  assert_eq(assembled.replay_state(), expanded_assembler.replay_state())
  let reused = @llm.BlockAssembler::new()
  let _ = @llm.assemble_assistant_stream([], reused)
  assert_eq(reused.blocks(), [])
}

///|
test "keeps epoch-millisecond timestamps through compaction and expansion (assistant-stream.ts:15)" {
  // A plausible `Date.now()` (~1.76e12), which the 32-bit `Int` this was first
  // ported as cannot hold at all. The accumulator stores a raw time per chunk
  // and reconstructs member times by adding packed gaps, so the widened field
  // has to survive both directions.
  let accumulator = @llm.AssistantStreamAccumulator::new()
  feed_timed(accumulator, 1760000000000, @llm.TextDelta(0, "hel"))
  feed_timed(accumulator, 1760000000006, @llm.TextDelta(0, "lo"))
  let stream = accumulator.snapshot()
  assert_eq(stream, [text_record(1760000000000, 0, [6], ["hel", "lo"])])
  let expanded = @llm.expand_assistant_stream(stream)
  assert_eq(expanded.length(), 2)
  assert_eq(expanded[0].time, 1760000000000L)
  assert_eq(expanded[1].time, 1760000000006L)
  assert_eq(expanded[0], timed(1760000000000, @llm.TextDelta(0, "hel")))
  assert_eq(
    @llm.assistant_stream_first_token_time(stream),
    Some(1760000000000L),
  )
  // The run reader answers from `time0` plus the gaps before the qualifying
  // member, so the first fragment is the epoch-millisecond timestamp itself.
  assert_eq(
    @llm.run_first_token_time(
      @llm.TextRun(1760000000000L, 0, [6], ["hel", "lo"]),
    ),
    Some(1760000000000L),
  )
}

///|
test "packs a gap only when it round-trips as a safe integer (assistant-stream.ts:94)" {
  // A gap below 2^53 packs: 4e9 is a safe integer and the addition round-trips,
  // which is exactly the TS `safeGap` condition. The 32-bit port could NOT pack
  // it — its two's-complement overflow test was standing in for a precision
  // check it had no width to express — so widening the timestamps restores the
  // TS behavior here as well as the field's range.
  let packed = @llm.AssistantStreamAccumulator::new()
  feed_timed(packed, 2000000000, @llm.TextDelta(1, "far"))
  feed_timed(packed, -2000000000, @llm.TextDelta(1, "apart"))
  assert_eq(packed.snapshot(), [
    text_record(2000000000, 1, [-4000000000], ["far", "apart"]),
  ])
  // The spec's own far-apart pair spans 2 * MAX_SAFE_INTEGER
  // (`assistant-stream.spec.ts:129-130`), beyond the bound, so each time starts
  // its own run rather than being recorded as a gap.
  let apart = @llm.AssistantStreamAccumulator::new()
  feed_timed(apart, 9007199254740991, @llm.TextDelta(1, "far"))
  feed_timed(apart, -9007199254740991, @llm.TextDelta(1, "apart"))
  assert_eq(apart.snapshot(), [
    text_record(9007199254740991, 1, [], ["far"]),
    text_record(-9007199254740991, 1, [], ["apart"]),
  ])
}
