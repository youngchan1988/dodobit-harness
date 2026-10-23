// Incremental chunk-to-message assembler: the single canonical assembly
// algorithm that builds an assistant message from a raw chunk stream while
// the agent loop logs the raw chunks for replay fidelity.
// Ported from deepseek-harness `packages/llm/llm/src/assembler.ts`.
//
// Deviation from the TS source: TS block types are open strings, so the
// assembler throws for unhandled types escaping the closed union at runtime.
// MoonBit `BlockType` is a closed enum, so those runtime-escape throws are
// unreachable here; the remaining invariant violations abort via `panic`.
//
// 0.2.1-rc.2 sync: `message()` takes provider/model attribution and no longer
// defaults the source to a `plugin` kind (upstream removed the shared
// `plugin` source kind); the port requires the attribution, as it requires
// the message identity.

///|
/// Mutable per-index assembly state for one streamed block.
/// Source: `assembler.ts` `PartialBlock`.
priv struct PartialBlock {
  block_type : BlockType
  mut text : String
  mut tool_call_id : ToolCallId?
  mut tool_call_name : String?
  mut tool_call_arguments : String
  /// Set by `BlockEnd` — authoritative, and freezes the partial.
  mut block : ContentBlock?
}

///|
/// Incrementally assembles raw `StreamChunk`s into complete `ContentBlock`s
/// and a final assistant `Message`.
///
/// Tolerant of delta-only protocols (no block-start/end); deltas arriving for
/// an index already closed by `BlockEnd` are ignored (malformed stream) so a
/// misbehaving adapter cannot grow memory or corrupt a completed block.
/// Source: `assembler.ts` `BlockAssembler`.
pub struct BlockAssembler {
  priv partials : Map[Int, PartialBlock]
  priv order : Array[Int]
  priv mut stored_usage : TokenUsage?
  priv mut stored_finish : FinishReason?
  priv mut stored_replay : ReplayEnvelope?
}

///|
/// Create an empty assembler.
pub fn BlockAssembler::new() -> BlockAssembler {
  {
    partials: Map([], capacity=16),
    order: [],
    stored_usage: None,
    stored_finish: None,
    stored_replay: None,
  }
}

///|
/// Feed one chunk into the assembly state. Source: `assembler.ts` `push`.
pub fn BlockAssembler::push(self : BlockAssembler, chunk : StreamChunk) -> Unit {
  match chunk {
    BlockStart(index, block_type) =>
      if !self.partials.contains(index) {
        self.order.push(index)
        self.partials[index] = {
          block_type,
          text: "",
          tool_call_id: None,
          tool_call_name: None,
          tool_call_arguments: "",
          block: None,
        }
      }
    TextDelta(index, text) => self.ensure(index, TextT).append_text(text)
    ReasoningDelta(index, text) =>
      self.ensure(index, ReasoningT).append_text(text)
    ToolCallDelta(index, id, name, arguments_delta) => {
      let partial = self.ensure(index, ToolCallT)
      if partial.block is None {
        // The TS wire type makes `id` required, but its assembler tolerates a
        // missing id at runtime; an empty id here plays that role.
        if id.value != "" {
          partial.tool_call_id = Some(id)
        }
        if name is Some(n) {
          partial.tool_call_name = Some(n)
        }
        partial.tool_call_arguments += arguments_delta
      }
    }
    BlockEnd(index, block) => {
      // First close wins; ignoring re-close stragglers keeps streamed output
      // and the final assembled block in agreement.
      let partial = self.ensure(index, block_type_of(block))
      if partial.block is None {
        partial.block = Some(block)
      }
    }
    Usage(usage) => self.stored_usage = Some(usage)
    Finish(reason, replay) => {
      self.stored_finish = Some(reason)
      self.stored_replay = replay
    }
  }
}

///|
/// Durable-fact setter used by tests and tooling; the stream feeds the same
/// values through `push`.
fn PartialBlock::append_text(self : PartialBlock, text : String) -> Unit {
  if self.block is None {
    self.text += text
  }
}

///|
/// The closed-union tag of an assembled block.
fn block_type_of(block : ContentBlock) -> BlockType {
  match block {
    Text(_) => TextT
    Reasoning(_) => ReasoningT
    Image(_) => ImageT
    File(_) => FileT
    ToolCall(_) => ToolCallT
    ToolAddition(_) => ToolAdditionT
    ToolRemoval(_) => ToolRemovalT
  }
}

///|
/// Get or create the partial for `index`, inferring the block type from the
/// first delta that names it. Source: `assembler.ts` `ensure`.
fn BlockAssembler::ensure(
  self : BlockAssembler,
  index : Int,
  block_type : BlockType,
) -> PartialBlock {
  match self.partials.get(index) {
    Some(partial) => partial
    None => {
      let partial = {
        block_type,
        text: "",
        tool_call_id: None,
        tool_call_name: None,
        tool_call_arguments: "",
        block: None,
      }
      self.partials[index] = partial
      self.order.push(index)
      partial
    }
  }
}

///|
/// Abort for a malformed stream this algorithm cannot name (the TS source
/// throws the equivalent diagnostic).
fn assembler_abort(index : Int) -> ContentBlock {
  println(
    "BlockAssembler: cannot assemble incomplete block of an unaccumulable type at index \{index}",
  )
  panic()
}

///|
/// Assemble one partial into a complete block. Source: `assembler.ts`
/// `assemble`. The unknown-type throw of the TS source is unreachable over a
/// closed enum.
fn BlockAssembler::assemble(
  _self : BlockAssembler,
  partial : PartialBlock,
  index : Int,
) -> ContentBlock {
  match partial.block {
    Some(block) => block
    None =>
      match partial.block_type {
        TextT => Text({ text: partial.text, })
        ReasoningT => Reasoning({ text: partial.text, })
        ToolCallT =>
          ToolCall({
            id: partial.tool_call_id.unwrap_or(tool_call_id("call-\{index}")),
            name: partial.tool_call_name.unwrap_or(""),
            arguments: partial.tool_call_arguments,
          })
        // Image/file/tool-result blocks only exist closed by `BlockEnd`,
        // which `partial.block` above already covers; an open one is a
        // malformed stream this algorithm cannot name.
        _ => assembler_abort(index)
      }
  }
}

///|
/// Invariant accessor: every index in `order` has a partial.
/// Source: `assembler.ts` `mustGet`.
fn BlockAssembler::must_get(self : BlockAssembler, index : Int) -> PartialBlock {
  match self.partials.get(index) {
    Some(partial) => partial
    None => {
      println(
        "BlockAssembler invariant violated: no partial for index \{index}",
      )
      panic()
    }
  }
}

///|
/// The one shared keep/drop decision over all seen blocks: max-token
/// truncation drops tool calls that cannot be executed safely. Emitted
/// blocks and replay metadata both derive from this result, so they cannot
/// disagree. Source: `assembler.ts` `assembled`.
fn BlockAssembler::assembled(
  self : BlockAssembler,
) -> (Array[ContentBlock], ReplayEnvelope?) {
  let all : Array[ContentBlock] = []
  for index in self.order {
    all.push(self.assemble(self.must_get(index), index))
  }
  let drop_tool_calls = match self.finish() {
    MaxTokens(_) => true
    _ => false
  }
  let blocks : Array[ContentBlock] = []
  let kept : Array[Bool] = []
  for block in all {
    let keep = !(drop_tool_calls && block is ToolCall(_))
    if keep {
      blocks.push(block)
    }
    kept.push(keep)
  }
  let envelope = self.stored_replay
  let replay = match envelope {
    None => None
    Some(envelope) =>
      match envelope.blocks {
        None => Some(envelope)
        Some(entries) =>
          if entries.length() != all.length() {
            None
          } else if !drop_tool_calls || blocks.length() == all.length() {
            Some(envelope)
          } else {
            let pruned : Array[String] = []
            for position, entry in entries {
              if kept[position] {
                pruned.push(entry)
              }
            }
            Some({ response: envelope.response, blocks: Some(pruned), })
          }
      }
  }
  (blocks, replay)
}

///|
/// Assemble all blocks seen so far, in stream order. An open block assembles
/// from its accumulated deltas. Source: `assembler.ts` `blocks`.
pub fn BlockAssembler::blocks(self : BlockAssembler) -> Array[ContentBlock] {
  self.assembled().0
}

///|
/// Assemble the prefix an interrupted stream can safely finalize: closed and
/// open text/reasoning blocks with non-whitespace content, in stream order.
/// Tool calls are omitted because interruption precedes dispatch; retaining
/// one would require a fabricated result. Source: `assembler.ts`
/// `interruptedBlocks`.
pub fn BlockAssembler::interrupted_blocks(
  self : BlockAssembler,
) -> Array[ContentBlock] {
  let blocks : Array[ContentBlock] = []
  for index in self.order {
    let partial = self.must_get(index)
    let block_type = match partial.block {
      Some(block) => block_type_of(block)
      None => partial.block_type
    }
    match block_type {
      TextT | ReasoningT => {
        let block = self.assemble(partial, index)
        if assemble_as_text(block).trim() != "" {
          blocks.push(block)
        }
      }
      _ => ()
    }
  }
  blocks
}

///|
/// Read the text of a text/reasoning block (the only kinds
/// `interrupted_blocks` assembles).
fn assemble_as_text(block : ContentBlock) -> String {
  match block {
    Text(text) => text.text
    Reasoning(text) => text.text
    _ => ""
  }
}

///|
/// Usage from the `Usage` chunk; `None` until one arrives.
pub fn BlockAssembler::usage(self : BlockAssembler) -> TokenUsage? {
  self.stored_usage
}

///|
/// Finish reason from the `Finish` chunk; `Stop` when the stream ended
/// without one. Source: `assembler.ts` `finish` getter.
pub fn BlockAssembler::finish(self : BlockAssembler) -> FinishReason {
  match self.stored_finish {
    Some(reason) => reason
    None => Stop
  }
}

///|
/// Replay metadata from the terminal finish chunk, if any, with per-block
/// entries pruned in step with `blocks`. `None` when the envelope's entries
/// do not align with the emitted blocks. Source: `assembler.ts`
/// `replayState` getter.
pub fn BlockAssembler::replay_state(self : BlockAssembler) -> ReplayEnvelope? {
  self.assembled().1
}

///|
/// The assembled assistant message. The source is provider/model attribution
/// (upstream takes `Omit<ModelMessageSource, 'kind'>`; there is no `plugin`
/// default source anymore). Source: `assembler.ts` `message`.
pub fn BlockAssembler::message(
  self : BlockAssembler,
  id~ : MessageId,
  provider~ : String,
  model~ : String,
  replay_state? : String? = None,
) -> Message {
  create_assistant_message(
    id~,
    content=self.blocks(),
    provider~,
    model~,
    replay_state~,
  )
}
