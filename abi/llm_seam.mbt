// The LLM seam backed by the host import. The loop calls `prepare_call` once
// per request and `stream` once per step; the host answers `stream` by running
// a synchronous network dispatch on its side and handing back chunk records.

///|
fn host_llm_seam(io : HostIo) -> @agent_loop.LlmSeam {
  {
    prepare_call: fn(_config, _signal, _configure) { Ok(None) },
    stream: fn(request) { host_stream(io, request) },
  }
}

///|
/// Serialize the model-facing request for the host, dispatch it, decode the
/// chunk records back into `StreamChunk`s.
fn host_stream(
  io : HostIo,
  request : @agent_loop.LoopRequest,
) -> Array[@llm.StreamChunk] raise {
  let response = (io.llm_request)(loop_request_to_json(request).stringify())
  let parsed = @json.parse(response)
  match parsed {
    Array(records) => {
      // While this import was running, the host may have fed the chunks into
      // the live attempt through `abi_llm_stream_feed` (real-network
      // streaming). Those records are already applied — re-pushing the
      // returned array would duplicate every delta — so an empty array turns
      // the caller's push loop into a no-op. Hosts that never feed (mock
      // dispatches) still return the full array here and take the burst path.
      // The error branch above deliberately wins over this gate: a stream
      // that died mid-flight after feeding must still settle as failed.
      if @agent_loop.live_attempt_fed() > 0 {
        return []
      }
      let chunks : Array[@llm.StreamChunk] = []
      for record in records {
        match decode_chunk(record) {
          Some(chunk) => chunks.push(chunk)
          None => ()
        }
      }
      chunks
    }
    Object(_) =>
      match field(parsed, "error") {
        Some(String(message)) => fail("llm request failed: \{message}")
        _ => fail("llm response has neither chunks nor an error")
      }
    _ => fail("llm response must be a JSON array")
  }
}

///|
fn loop_request_to_json(request : @agent_loop.LoopRequest) -> Json {
  Json::object({
    "provider": Json::string(request.provider),
    "model": Json::string(request.model),
    "messages": Json::array(
      request.messages.map(fn(message) { @agent_loop.message_to_json(message) }),
    ),
    "tools": match request.tools {
      Some(tools) =>
        Json::array(tools.map(fn(tool) { tool_schema_to_json(tool) }))
      None => Json::null()
    },
  })
}

///|
fn tool_schema_to_json(schema : @llm.ToolSchema) -> Json {
  Json::object({
    "name": Json::string(schema.name),
    "description": Json::string(schema.description),
    "parameters": schema.parameters,
  })
}

///|
fn field(value : Json, key : String) -> Json? {
  match value {
    Object(entries) => entries.get(key)
    _ => None
  }
}

///|
fn field_string(value : Json, key : String) -> String? {
  match field(value, key) {
    Some(String(text)) => Some(text)
    _ => None
  }
}

///|
fn field_number(value : Json, key : String) -> Int? {
  match field(value, key) {
    Some(Number(number, ..)) => Some(number.to_int())
    _ => None
  }
}

///|
/// One chunk record from the host. The wire is
/// `{"t": kind, "i": index, ...}` with kinds start/text/reasoning/toolcall/
/// end/usage/finish; `decode_chunk` accepts unknown kinds by skipping.
fn decode_chunk(record : Json) -> @llm.StreamChunk? {
  let kind = match field_string(record, "t") {
    Some(kind) => kind
    None => return None
  }
  let index = field_number(record, "i").unwrap_or(0)
  match kind {
    "start" => {
      let block_type = match field_string(record, "b") {
        Some("reasoning") => @llm.ReasoningT
        Some("tool_call") => @llm.ToolCallT
        _ => @llm.TextT
      }
      Some(@llm.BlockStart(index, block_type))
    }
    "text" =>
      match field_string(record, "d") {
        Some(delta) => Some(@llm.TextDelta(index, delta))
        None => None
      }
    "reasoning" =>
      match field_string(record, "d") {
        Some(delta) => Some(@llm.ReasoningDelta(index, delta))
        None => None
      }
    "toolcall" =>
      match (field_string(record, "id"), field_string(record, "args")) {
        (Some(id), Some(args)) =>
          Some(
            @llm.ToolCallDelta(
              index,
              @llm.tool_call_id(id),
              field_string(record, "name"),
              args,
            ),
          )
        _ => None
      }
    "end" => {
      let block = match field(record, "block") {
        Some(block) => content_block_from_record(block)
        None => None
      }
      match block {
        Some(block) => Some(@llm.BlockEnd(index, block))
        None => None
      }
    }
    "usage" =>
      Some(
        @llm.Usage({
          input_tokens: field_number(record, "in").unwrap_or(0),
          output_tokens: field_number(record, "out").unwrap_or(0),
          total_tokens: field_number(record, "total"),
          cache_read_tokens: field_number(record, "cache_read"),
          cache_write_tokens: field_number(record, "cache_write"),
          reasoning_tokens: field_number(record, "reasoning"),
        }),
      )
    "finish" => Some(@llm.Finish(finish_reason_from_record(record), None))
    _ => None
  }
}

///|
fn content_block_from_record(block : Json) -> @llm.ContentBlock? {
  match field_string(block, "type") {
    Some("text") =>
      match field_string(block, "text") {
        Some(text) => Some(@llm.Text({ text }))
        None => None
      }
    Some("reasoning") =>
      match field_string(block, "text") {
        Some(text) => Some(@llm.Reasoning({ text }))
        None => None
      }
    Some("tool_call") =>
      match (field_string(block, "id"), field_string(block, "name")) {
        (Some(id), Some(name)) =>
          Some(
            @llm.ToolCall({
              id: @llm.tool_call_id(id),
              name,
              arguments: field_string(block, "arguments").unwrap_or(""),
            }),
          )
        _ => None
      }
    _ => None
  }
}

///|
fn finish_reason_from_record(record : Json) -> @llm.FinishReason {
  match field_string(record, "r") {
    Some("tool_calls") => @llm.ToolCalls
    Some("max_tokens") => @llm.MaxTokens
    Some("error") =>
      @llm.Error({
        message: field_string(record, "message").unwrap_or("unknown"),
        code: field_string(record, "code").unwrap_or("llm_error"),
        status: field_number(record, "status"),
        provider_retry_after_ms: None,
        request_id: None,
        offload_images: None,
      })
    _ => @llm.Stop
  }
}
