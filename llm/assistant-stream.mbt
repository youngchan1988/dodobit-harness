// Lossless compact representation of one model-stream attempt, plus
// record-level readers that answer common consumer questions without
// materializing members.
// Ported from deepseek-harness `packages/llm/llm/src/assistant-stream.ts`.
//
// Deviations from the TS source, documented deliberately:
// - Timestamps are `Int64`. TS types them `number`; the port first used 32-bit
//   `Int`, which cannot hold the epoch-millisecond timestamps the field
//   documents, and the gate caught the contradiction. `Int64` was chosen over
//   `Double` because TS's `number` domain is wider than its ACCEPTED domain:
//   `push` rejects a non-safe-integer time at runtime
//   (`tests/assistant-stream.spec.ts:150` passes `time: 0.5` and expects a
//   throw), and an exact integer type keeps that guard unreachable — the same
//   "typed input makes the TS runtime validators unreachable" policy the rest
//   of this port already declares. It also makes gap arithmetic exact, where
//   the TS source relies on staying inside 2^53. The residual is that a time
//   beyond 2^53 is representable here and would be rejected there; see
//   `is_safe_integer`.
// - The typed enum makes the TS runtime validators (validateRecord /
//   exactKeys / stringArray) unreachable; deep validation belongs to the
//   future JSON durable-boundary layer that decodes records.
// - Tool-call delta `name` is `Option[String]`, which is exactly TS's
//   present-or-absent `name` property (including the empty-name rule).

///|
/// One model chunk paired with its original Session timestamp.
/// Source: `assistant-stream.ts` `TimedStreamChunk`.
pub(all) struct TimedStreamChunk {
  /// Session timestamp in Unix epoch milliseconds.
  time : Int64
  chunk : StreamChunk
} derive(Eq, Debug)

///|
/// One packed delta run: every compact record except a raw chunk. Fields in
/// order: time0, index, dt (gaps between position times), then the kind's
/// fragments; ToolCallRun adds the call id and optional name.
/// Source: `assistant-stream.ts` `AssistantStreamRun`.
pub(all) enum AssistantStreamRun {
  TextRun(Int64, Int, Array[Int64], Array[String])
  ReasoningRun(Int64, Int, Array[Int64], Array[String])
  ToolCallRun(Int64, Int, Array[Int64], ToolCallId, String?, Array[String])
} derive(Eq, Debug)

///|
/// Lossless compact records embedded in durable Assistant attempt events.
/// Source: `assistant-stream.ts` `AssistantStreamRecord`.
pub(all) enum AssistantStreamRecord {
  Run(AssistantStreamRun)
  Chunk(Int64, StreamChunk)
} derive(Eq, Debug)

///|
/// Whether the character counts as whitespace for the visibility readers.
/// TS uses the `\S` class; the ASCII whitespace set covers the fragments
/// adapters emit and keeps the predicate allocation-free.
fn is_whitespace_char(ch : Char) -> Bool {
  match ch {
    ' '
    | '\t'
    | '\n'
    | '\r'
    | '\u{0B}'
    | '\u{0C}'
    | '\u{00A0}'
    | '\u{1680}'
    | '\u{2028}'
    | '\u{2029}'
    | '\u{202F}'
    | '\u{205F}'
    | '\u{3000}'
    | '\u{FEFF}' => true
    _ => ch >= '\u{2000}' && ch <= '\u{200A}'
  }
}

///|
/// True when the text carries at least one non-whitespace character.
/// Source: `assistant-stream.ts` `hasNonWhitespace`.
fn has_non_whitespace(text : String) -> Bool {
  for ch in text.iter() {
    if !is_whitespace_char(ch) {
      return true
    }
  }
  false
}

///|
/// Join string fragments without separators (TS `Array.prototype.join('')`).
fn join_fragments(parts : Array[String]) -> String {
  let buf = StringBuilder()
  for part in parts {
    buf.write_string(part)
  }
  buf.to_string()
}

///|
/// The one shared visibility decision for a completed block.
/// Source: `assistant-stream.ts` `blockIsVisible`.
fn block_is_visible(block : ContentBlock) -> Bool {
  match block {
    ToolCall(_) => false
    Text(text) => has_non_whitespace(text.text)
    Reasoning(text) => has_non_whitespace(text.text)
    _ => true
  }
}

///|
/// Whether one chunk carries the model's first output token for latency
/// measurement: a non-empty text, reasoning, or tool-call arguments fragment,
/// and every name-bearing tool-call delta; never block, usage, or finish
/// chunks. Source: `assistant-stream.ts` `isTokenDelta`.
pub fn is_token_delta(chunk : StreamChunk) -> Bool {
  match chunk {
    TextDelta(_, text) => text != ""
    ReasoningDelta(_, text) => text != ""
    ToolCallDelta(_, _, name, arguments_delta) =>
      arguments_delta != "" || !(name is None)
    _ => false
  }
}

///|
/// Whether one chunk by itself contributes reader-visible transcript content.
/// Text and reasoning count only with non-whitespace content; a block of any
/// other kind counts at its start and its end, except a tool call, which is
/// protocol rather than content. Usage and finish never count.
/// Source: `assistant-stream.ts` `isVisibleChunk`.
pub fn is_visible_chunk(chunk : StreamChunk) -> Bool {
  match chunk {
    TextDelta(_, text) => has_non_whitespace(text)
    ReasoningDelta(_, text) => has_non_whitespace(text)
    BlockStart(_, block_type) =>
      match block_type {
        TextT | ReasoningT | ToolCallT => false
        _ => true
      }
    BlockEnd(_, block) => block_is_visible(block)
    _ => false
  }
}

///|
/// Whether one chunk carries non-whitespace text, as a text delta or a
/// completed text block. Reasoning, tool calls, and other block kinds never
/// count. Source: `assistant-stream.ts` `chunkHasVisibleText`.
pub fn chunk_has_visible_text(chunk : StreamChunk) -> Bool {
  match chunk {
    TextDelta(_, text) => has_non_whitespace(text)
    BlockEnd(_, Text(text)) => has_non_whitespace(text.text)
    _ => false
  }
}

///|
/// Mutable packing state for one run under accumulation.
/// Source: `assistant-stream.ts` `MutableRecord` run arm.
priv struct RunState {
  kind : RunKind
  time0 : Int64
  index : Int
  dt : Array[Int64]
  fragments : Array[String]
  tool_call_id : ToolCallId?
  name : String?
  mut last_time : Int64
}

///|
priv enum RunKind {
  TextK
  ReasoningK
  ToolCallK
} derive(Eq)

///|
priv enum MutableRecord {
  Run(RunState)
  Raw(Int64, StreamChunk)
}

///|
/// Incrementally compacts one attempt without retaining a second raw-chunk
/// list. Source: `assistant-stream.ts` `AssistantStreamAccumulator`.
pub struct AssistantStreamAccumulator {
  priv records : Array[MutableRecord]
}

///|
/// Create an empty accumulator.
pub fn AssistantStreamAccumulator::new() -> AssistantStreamAccumulator {
  { records: [], }
}

///|
/// Whether a value is exactly representable as a JSON number.
///
/// `Number.isSafeInteger`, which the TS gap check calls: at most 2^53 - 1 in
/// magnitude. Beyond that bound consecutive doubles are no longer consecutive
/// integers, so a gap could not round-trip through JSON. An exact integer type
/// also makes this the widest ACCEPTED timestamp, which is where the port is
/// marginally more permissive than TS — see the file header.
fn is_safe_integer(value : Int64) -> Bool {
  value >= -9007199254740991L && value <= 9007199254740991L
}

///|
/// The gap between two member times when representable.
/// Source: `assistant-stream.ts:94` `safeGap`. A non-representable gap starts a
/// new run exactly as in the TS source.
///
/// The earlier 32-bit port replaced this with a two's-complement overflow test,
/// which only existed because `Int` cannot hold an epoch-millisecond timestamp;
/// widening the timestamps lets the round-trip check stand as written.
fn safe_gap(previous : Int64, next : Int64) -> Int64? {
  let gap = next - previous
  if is_safe_integer(gap) && previous + gap == next {
    Some(gap)
  } else {
    None
  }
}

///|
/// The accumulator's last record, if any.
fn AssistantStreamAccumulator::previous(
  self : AssistantStreamAccumulator,
) -> MutableRecord? {
  let length = self.records.length()
  if length == 0 {
    None
  } else {
    Some(self.records[length - 1])
  }
}

///|
/// Add one timed chunk to the compact attempt stream. Returns a detached
/// copy for assembly and live publication. Source: `assistant-stream.ts`
/// `push`.
pub fn AssistantStreamAccumulator::push(
  self : AssistantStreamAccumulator,
  value : TimedStreamChunk,
) -> TimedStreamChunk {
  let timed = { time: value.time, chunk: value.chunk, }
  let previous = self.previous()
  match value.chunk {
    TextDelta(index, text) =>
      self.push_delta(previous, index, TextK, value.time, text, timed)
    ReasoningDelta(index, text) =>
      self.push_delta(previous, index, ReasoningK, value.time, text, timed)
    ToolCallDelta(index, id, name, arguments_delta) => {
      // A call with no identity is not packable; it is retained raw.
      if id.value == "" || name == Some("") {
        self.records.push(Raw(value.time, value.chunk))
        return timed
      }
      let packable = match previous {
        Some(Run(state)) =>
          state.kind == ToolCallK &&
          state.index == index &&
          state.tool_call_id == Some(id) &&
          state.name == name
        _ => false
      }
      if packable {
        match previous {
          Some(Run(state)) => {
            state.dt.push(value.time - state.last_time)
            state.fragments.push(arguments_delta)
            state.last_time = value.time
          }
          _ => ()
        }
      } else {
        self.records.push(
          Run({
            kind: ToolCallK,
            time0: value.time,
            index,
            dt: [],
            fragments: [arguments_delta],
            tool_call_id: Some(id),
            name,
            last_time: value.time,
          }),
        )
      }
      timed
    }
    // Chunk types the accumulator never packs appear as raw records.
    _ => {
      self.records.push(Raw(value.time, value.chunk))
      timed
    }
  }
}

///|
/// Pack or open a text/reasoning run for one delta. Source:
/// `assistant-stream.ts` `push` text-delta/reasoning-delta arms.
fn AssistantStreamAccumulator::push_delta(
  self : AssistantStreamAccumulator,
  previous : MutableRecord?,
  index : Int,
  kind : RunKind,
  time : Int64,
  text : String,
  timed : TimedStreamChunk,
) -> TimedStreamChunk {
  let packable = match previous {
    Some(Run(state)) =>
      state.kind == kind &&
      state.index == index &&
      safe_gap(state.last_time, time) is Some(_)
    _ => false
  }
  if packable {
    match previous {
      Some(Run(state)) => {
        state.dt.push(time - state.last_time)
        state.fragments.push(text)
        state.last_time = time
      }
      _ => ()
    }
  } else {
    self.records.push(
      Run({
        kind,
        time0: time,
        index,
        dt: [],
        fragments: [text],
        tool_call_id: None,
        name: None,
        last_time: time,
      }),
    )
  }
  timed
}

///|
/// Return the current compact attempt stream: a detached immutable record
/// list suitable for a durable event. Source: `assistant-stream.ts`
/// `snapshot`.
pub fn AssistantStreamAccumulator::snapshot(
  self : AssistantStreamAccumulator,
) -> Array[AssistantStreamRecord] {
  let records : Array[AssistantStreamRecord] = []
  for record in self.records {
    match record {
      Raw(time, chunk) => records.push(Chunk(time, chunk))
      Run(state) => {
        let dt = []
        for gap in state.dt {
          dt.push(gap)
        }
        let fragments = []
        for fragment in state.fragments {
          fragments.push(fragment)
        }
        records.push(
          match state.kind {
            TextK => Run(TextRun(state.time0, state.index, dt, fragments))
            ReasoningK =>
              Run(ReasoningRun(state.time0, state.index, dt, fragments))
            ToolCallK =>
              Run(
                ToolCallRun(
                  state.time0,
                  state.index,
                  dt,
                  state.tool_call_id.unwrap_or(tool_call_id("")),
                  state.name,
                  fragments,
                ),
              )
          },
        )
      }
    }
  }
  records
}

///|
/// Expand compact records into the exact timed chunk sequence, preserving
/// every original delta boundary. Source: `assistant-stream.ts`
/// `expandAssistantStream`.
pub fn expand_assistant_stream(
  stream : Array[AssistantStreamRecord],
) -> Array[TimedStreamChunk] {
  let chunks : Array[TimedStreamChunk] = []
  for candidate in stream {
    match candidate {
      Chunk(time, chunk) => chunks.push({ time, chunk, })
      Run(run) =>
        match run {
          TextRun(time0, index, dt, texts) => {
            let mut time = time0
            for position, fragment in texts {
              if position > 0 {
                time += dt[position - 1]
              }
              chunks.push({ time, chunk: TextDelta(index, fragment), })
            }
          }
          ReasoningRun(time0, index, dt, texts) => {
            let mut time = time0
            for position, fragment in texts {
              if position > 0 {
                time += dt[position - 1]
              }
              chunks.push({ time, chunk: ReasoningDelta(index, fragment), })
            }
          }
          ToolCallRun(time0, index, dt, id, name, args) => {
            let mut time = time0
            for position, fragment in args {
              if position > 0 {
                time += dt[position - 1]
              }
              chunks.push({
                time,
                chunk: ToolCallDelta(index, id, name, fragment),
              })
            }
          }
        }
    }
  }
  chunks
}

///|
/// Time of the first position of one packed run that `is_token_delta` accepts:
/// a name-bearing tool-call run starts at its first position, otherwise the
/// first non-empty fragment. Source: `assistant-stream.ts`
/// `runFirstTokenTime`.
pub fn run_first_token_time(run : AssistantStreamRun) -> Int64? {
  match run {
    ToolCallRun(time0, _, _, _, name, _) =>
      match name {
        Some(_) => Some(time0)
        None => first_run_member_time(run, fragment => fragment != "")
      }
    _ => first_run_member_time(run, fragment => fragment != "")
  }
}

///|
/// Time of the first position of one packed run that `is_visible_chunk`
/// accepts: the first non-whitespace text or reasoning fragment. A tool-call
/// run has none. Source: `assistant-stream.ts` `runFirstVisibleTime`.
pub fn run_first_visible_time(run : AssistantStreamRun) -> Int64? {
  match run {
    ToolCallRun(_, _, _, _, _, _) => None
    _ => first_run_member_time(run, has_non_whitespace)
  }
}

///|
/// Walk one run's members in time order, returning the first fragment the
/// predicate accepts. Source: `assistant-stream.ts` `firstRunMemberTime`.
fn first_run_member_time(
  run : AssistantStreamRun,
  predicate : (String) -> Bool,
) -> Int64? {
  let (time0, dt, fragments) = match run {
    TextRun(time0, _, dt, texts) => (time0, dt, texts)
    ReasoningRun(time0, _, dt, texts) => (time0, dt, texts)
    ToolCallRun(time0, _, dt, _, _, args) => (time0, dt, args)
  }
  let mut time = time0
  for position, fragment in fragments {
    if position > 0 {
      time += dt[position - 1]
    }
    if predicate(fragment) {
      return Some(time)
    }
  }
  None
}

///|
/// Time of the first token in one compact stream per `is_token_delta`,
/// stopping at the first qualifying position. Source:
/// `assistant-stream.ts` `assistantStreamFirstTokenTime`.
pub fn assistant_stream_first_token_time(
  stream : Array[AssistantStreamRecord],
) -> Int64? {
  for record in stream {
    let time = match record {
      Chunk(time, chunk) =>
        if is_token_delta(chunk) {
          Some(time)
        } else {
          None
        }
      Run(run) => run_first_token_time(run)
    }
    if time is Some(_) {
      return time
    }
  }
  None
}

///|
/// Whether one compact stream carries any reader-visible content per
/// `is_visible_chunk`, stopping at the first qualifying position. Source:
/// `assistant-stream.ts` `assistantStreamHasVisibleContent`.
pub fn assistant_stream_has_visible_content(
  stream : Array[AssistantStreamRecord],
) -> Bool {
  for record in stream {
    let visible = match record {
      Chunk(_, chunk) => is_visible_chunk(chunk)
      Run(run) => run_first_visible_time(run) is Some(_)
    }
    if visible {
      return true
    }
  }
  false
}

///|
/// Whether one compact stream carries non-whitespace text per
/// `chunk_has_visible_text`, stopping at the first qualifying position.
/// Source: `assistant-stream.ts` `assistantStreamHasVisibleText`.
pub fn assistant_stream_has_visible_text(
  stream : Array[AssistantStreamRecord],
) -> Bool {
  for record in stream {
    let visible = match record {
      Chunk(_, chunk) => chunk_has_visible_text(chunk)
      Run(TextRun(_, _, _, texts)) => {
        let mut found = false
        for text in texts {
          if has_non_whitespace(text) {
            found = true
            break
          }
        }
        found
      }
      _ => false
    }
    if visible {
      return true
    }
  }
  false
}

///|
/// The last raw chunk of one never-packed type, scanning backwards and
/// stopping at the first hit. Source: `assistant-stream.ts`
/// `lastAssistantStreamChunk`.
pub fn last_assistant_stream_chunk(
  stream : Array[AssistantStreamRecord],
  kind : RawChunkType,
) -> StreamChunk? {
  let mut index = stream.length() - 1
  while index >= 0 {
    match stream[index] {
      Chunk(_, chunk) =>
        if raw_chunk_type_of(chunk) == Some(kind) {
          return Some(chunk)
        }
      _ => ()
    }
    index -= 1
  }
  None
}

///|
/// Every raw chunk of one never-packed type, in stream order. Source:
/// `assistant-stream.ts` `assistantStreamChunks`.
pub fn assistant_stream_chunks(
  stream : Array[AssistantStreamRecord],
  kind : RawChunkType,
) -> Array[StreamChunk] {
  let chunks : Array[StreamChunk] = []
  for record in stream {
    match record {
      Chunk(_, chunk) =>
        if raw_chunk_type_of(chunk) == Some(kind) {
          chunks.push(chunk)
        }
      _ => ()
    }
  }
  chunks
}

///|
/// Chunk kinds the packer never compiles into runs, so every occurrence is a
/// raw record. Source: `assistant-stream.ts` `RawStreamChunkType`.
pub(all) enum RawChunkType {
  BlockStartT
  BlockEndT
  UsageT
  FinishT
} derive(Eq)

///|
/// The never-packed kind of a raw chunk, or None for delta kinds.
fn raw_chunk_type_of(chunk : StreamChunk) -> RawChunkType? {
  match chunk {
    BlockStart(_, _) => Some(BlockStartT)
    BlockEnd(_, _) => Some(BlockEndT)
    Usage(_) => Some(UsageT)
    Finish(_, _) => Some(FinishT)
    TextDelta(_, _) => None
    ReasoningDelta(_, _) => None
    ToolCallDelta(_, _, _, _) => None
  }
}

///|
/// Every streamed text-delta fragment joined in stream order; reasoning and
/// tool-call fragments are excluded. Source: `assistant-stream.ts`
/// `joinAssistantStreamText`.
pub fn join_assistant_stream_text(
  stream : Array[AssistantStreamRecord],
) -> String {
  let parts : Array[String] = []
  for record in stream {
    match record {
      Run(TextRun(_, _, _, texts)) => parts.push(join_fragments(texts))
      Chunk(_, TextDelta(_, text)) => parts.push(text)
      _ => ()
    }
  }
  join_fragments(parts)
}

///|
/// Feed one compact stream into a `BlockAssembler` without materializing
/// members: each run contributes one delta carrying its joined fragments,
/// which assembles the same blocks as the original per-position deltas because
/// assembly only concatenates them. The records are trusted, not validated.
/// Source: `assistant-stream.ts` `assembleAssistantStream`.
pub fn assemble_assistant_stream(
  stream : Array[AssistantStreamRecord],
  assembler : BlockAssembler,
) -> BlockAssembler {
  for record in stream {
    match record {
      Chunk(_, chunk) => assembler.push(chunk)
      Run(TextRun(_, index, _, texts)) =>
        assembler.push(TextDelta(index, join_fragments(texts)))
      Run(ReasoningRun(_, index, _, texts)) =>
        assembler.push(ReasoningDelta(index, join_fragments(texts)))
      Run(ToolCallRun(_, index, _, id, name, args)) =>
        assembler.push(ToolCallDelta(index, id, name, join_fragments(args)))
    }
  }
  assembler
}
