// Serialization of assistant-stream notification frames for the host.
//
// The chunk payload reuses the `host_llm_request` wire vocabulary (t-tagged
// records, see `llm_seam.mbt`) so the desktop parses both directions with one
// decoder.

///|
fn stream_frame_to_json(frame : @agent.AssistantStreamFrame) -> Json {
  match frame {
    @agent.Start(start) =>
      Json::object({
        "kind": Json::string("start"),
        "attemptId": Json::string(start.attempt_id.value),
        "revision": Json::number(start.revision.to_double()),
        "turn": Json::number(start.turn.to_double()),
        "step": Json::number(start.step.to_double()),
      })
    @agent.Chunk(chunk) =>
      Json::object({
        "kind": Json::string("chunk"),
        "attemptId": Json::string(chunk.attempt_id.value),
        "revision": Json::number(chunk.revision.to_double()),
        "index": Json::number(chunk.index.to_double()),
        "time": Json::number(chunk.time.to_double()),
        "chunk": stream_chunk_to_json(chunk.chunk),
      })
    @agent.End(done) =>
      Json::object({
        "kind": Json::string("end"),
        "attemptId": Json::string(done.attempt_id.value),
        "revision": Json::number(done.revision.to_double()),
        "index": Json::number(done.index.to_double()),
        "outcome": stream_outcome_to_json(done.outcome),
      })
  }
}

///|
fn stream_outcome_to_json(outcome : @agent.StreamOutcome) -> Json {
  match outcome {
    @agent.Committed(kind, seq) =>
      Json::object({
        "committed": Json::string(match kind {
          @agent.AssistantMessage => "assistant-message"
          @agent.AssistantAttempt => "assistant-attempt"
        }),
        "seq": Json::number(seq.value.to_double()),
      })
    @agent.Abandoned => Json::object({ "abandoned": Json::boolean(true) })
  }
}

///|
fn stream_chunk_to_json(chunk : @llm.StreamChunk) -> Json {
  match chunk {
    @llm.BlockStart(index, block_type) =>
      Json::object({
        "t": Json::string("start"),
        "i": Json::number(index.to_double()),
        "b": Json::string(block_type_to_wire(block_type)),
      })
    @llm.TextDelta(index, delta) =>
      Json::object({
        "t": Json::string("text"),
        "i": Json::number(index.to_double()),
        "d": Json::string(delta),
      })
    @llm.ReasoningDelta(index, delta) =>
      Json::object({
        "t": Json::string("reasoning"),
        "i": Json::number(index.to_double()),
        "d": Json::string(delta),
      })
    @llm.ToolCallDelta(index, id, name, delta) => {
      let fields : Map[String, Json] = Map::new()
      fields["t"] = Json::string("toolcall")
      fields["i"] = Json::number(index.to_double())
      fields["id"] = Json::string(id.value)
      match name {
        Some(name) => fields["name"] = Json::string(name)
        None => ()
      }
      fields["d"] = Json::string(delta)
      Json::object(fields)
    }
    @llm.BlockEnd(index, block) =>
      Json::object({
        "t": Json::string("end"),
        "i": Json::number(index.to_double()),
        "block": content_block_to_json(block),
      })
    @llm.Usage(usage) => {
      let fields : Map[String, Json] = Map::new()
      fields["t"] = Json::string("usage")
      fields["in"] = Json::number(usage.input_tokens.to_double())
      fields["out"] = Json::number(usage.output_tokens.to_double())
      optional_number(fields, "total", usage.total_tokens)
      optional_number(fields, "cacheRead", usage.cache_read_tokens)
      optional_number(fields, "cacheWrite", usage.cache_write_tokens)
      optional_number(fields, "reasoning", usage.reasoning_tokens)
      Json::object(fields)
    }
    @llm.Finish(reason, _) => finish_reason_to_json(reason)
  }
}

///|
fn optional_number(fields : Map[String, Json], key : String, value : Int?) -> Unit {
  match value {
    Some(value) => fields[key] = Json::number(value.to_double())
    None => ()
  }
}

///|
fn block_type_to_wire(block_type : @llm.BlockType) -> String {
  match block_type {
    @llm.TextT => "text"
    @llm.ReasoningT => "reasoning"
    @llm.ImageT => "image"
    @llm.FileT => "file"
    @llm.ToolCallT => "toolcall"
    @llm.ToolAdditionT => "tool-addition"
    @llm.ToolRemovalT => "tool-removal"
  }
}

///|
fn content_block_to_json(block : @llm.ContentBlock) -> Json {
  match block {
    @llm.Text(text) => Json::object({ "type": Json::string("text"), "text": Json::string(text.text) })
    @llm.Reasoning(reasoning) =>
      Json::object({ "type": Json::string("reasoning"), "text": Json::string(reasoning.text) })
    @llm.Image(_) => Json::object({ "type": Json::string("image") })
    @llm.File(_) => Json::object({ "type": Json::string("file") })
    @llm.ToolCall(call) =>
      Json::object({
        "type": Json::string("toolcall"),
        "id": Json::string(call.id.value),
        "name": Json::string(call.name),
        "arguments": Json::string(call.arguments),
      })
    @llm.ToolAddition(name) =>
      Json::object({ "type": Json::string("tool-addition"), "name": Json::string(name) })
    @llm.ToolRemoval(name) =>
      Json::object({ "type": Json::string("tool-removal"), "name": Json::string(name) })
  }
}

///|
fn finish_reason_to_json(reason : @llm.FinishReason) -> Json {
  let wire = match reason {
    @llm.Stop => "stop"
    @llm.ToolCalls => "tool_calls"
    @llm.MaxTokens => "max_tokens"
    @llm.Aborted(_) => "aborted"
    @llm.Error(_) => "error"
  }
  let fields : Map[String, Json] = Map::new()
  fields["t"] = Json::string("finish")
  fields["r"] = Json::string(wire)
  match reason {
    @llm.Aborted(failure) | @llm.Error(failure) =>
      fields["e"] = Json::object({
        "message": Json::string(failure.message),
        "code": Json::string(failure.code),
      })
    _ => ()
  }
  Json::object(fields)
}
