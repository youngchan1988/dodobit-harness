// V3 content tags and request-tool fields admitted before v4 interpretation.
//
// Ported from deepseek-harness
// `packages/session/session-format-v3-to-v4/src/content.ts` (95 lines).
//
// Deviations from the TS source, all deliberate:
// - TS shares unchanged arrays and blocks by object identity (`content ===
//   message['content']`) and skips a rebuild when nothing moved. The port
//   compares JSON values instead, and always rebuilds the record that owns a
//   changed member; the source event is never mutated, which is the property
//   the specs read back through `structuredClone`.
// - `migrateV3Content` takes `SessionFormatJsonValue | undefined`. Both the
//   absent and the non-array cases are the same refusal, so the port takes
//   `Json?`.
// - `mapEventMessages` takes a `Result`-returning transform (see
//   `sources.mbt`), so the raising message conversion is wrapped at the one
//   call site instead of throwing through the traversal.

///|
/// Content kinds the released v3 writer could produce. Everything else is an
/// extension tag and becomes `plugin:<type>`.
/// Source: `content.ts:8` `V3_BLOCK_TYPES`.
let v3_block_types : Array[String] = [
  "text", "reasoning", "image", "file", "tool-call", "tool-result",
]

///|
/// Convert one content block tag, keeping its other members untouched.
/// Source: `content.ts:11` `migrateBlock`.
fn migrate_v3_block_raise(
  value : Json,
  subject : String,
) -> Json raise SessionFormatError {
  let block = match json_object_or_none(value) {
    Some(block) => block
    None =>
      raise Invalid(subject + " requires content blocks with string type tags")
  }
  let tag = match block.get("type") {
    Some(String(tag)) => tag
    _ =>
      raise Invalid(subject + " requires content blocks with string type tags")
  }
  if v3_block_types.contains(tag) {
    return value
  }
  Json::object(json_record_with(block, "type", Json::string("plugin:" + tag)))
}

///|
/// Convert declared content tags while keeping arguments and extension data
/// opaque. Source: `content.ts:24` `migrateV3Content`.
pub fn migrate_v3_content(
  value : Json?,
  subject : String,
) -> Result[Array[Json], SessionFormatError] {
  Ok(migrate_v3_content_raise(value, subject)) catch {
    error => Err(error)
  }
}

///|
/// The raising body of `migrate_v3_content`.
fn migrate_v3_content_raise(
  value : Json?,
  subject : String,
) -> Array[Json] raise SessionFormatError {
  let blocks = match value {
    Some(Array(blocks)) => blocks
    _ => raise Invalid(subject + " content must be an array")
  }
  let mapped : Array[Json] = []
  for index, block in blocks {
    mapped.push(
      migrate_v3_block_raise(block, subject + "[" + index.to_string() + "]"),
    )
  }
  mapped
}

///|
/// Convert the content of one declared message slot.
/// Source: `content.ts:33` `migrateMessage`.
fn migrate_v3_message_raise(
  message : Map[String, Json],
  subject : String,
) -> Map[String, Json] raise SessionFormatError {
  let content = migrate_v3_content_raise(message.get("content"), subject)
  if message.get("content") == Some(Json::array(content)) {
    return message
  }
  json_record_with(message, "content", Json::array(content))
}

///|
/// Convert one assistant stream chunk's block tag.
/// Source: `content.ts:38` `migrateChunk`.
fn migrate_v3_chunk_raise(
  value : Json,
  subject : String,
) -> Json raise SessionFormatError {
  let chunk = match json_object_or_none(value) {
    Some(chunk) => chunk
    None => return value
  }
  if chunk.get("type") == Some(Json::string("block-end")) {
    let original = chunk.get("block").unwrap_or(Json::null())
    let block = migrate_v3_block_raise(original, subject + ".block")
    return if block == original {
      value
    } else {
      Json::object(json_record_with(chunk, "block", block))
    }
  }
  if chunk.get("type") != Some(Json::string("block-start")) {
    return value
  }
  let original = match chunk.get("blockType") {
    Some(String(block_type)) => block_type
    _ => raise Invalid(subject + " blockType must be a string")
  }
  let block_type = if v3_block_types.contains(original) {
    original
  } else {
    "plugin:" + original
  }
  if block_type == original {
    value
  } else {
    Json::object(json_record_with(chunk, "blockType", Json::string(block_type)))
  }
}

///|
/// Convert declared v3 extension content and stream tags after canonical result
/// lifting. Source: `content.ts:55` `migrateV3EventContent`.
pub fn migrate_v3_event_content(
  event : SessionFormatEvent,
) -> Result[SessionFormatEvent, SessionFormatError] {
  Ok(migrate_v3_event_content_raise(event)) catch {
    error => Err(error)
  }
}

///|
/// The raising body of `migrate_v3_event_content`.
fn migrate_v3_event_content_raise(
  event : SessionFormatEvent,
) -> SessionFormatEvent raise SessionFormatError {
  let subject = "format v3 " + event.type_ + " at seq " + event.seq.to_string()
  let mapped = map_event_messages_raise(event, fn(message) {
    Ok(migrate_v3_message_raise(message, subject)) catch {
      error => Err(error)
    }
  })
  let original = match json_object_or_none(mapped.data) {
    Some(data) => data
    None => return mapped
  }
  // The working record is a shallow copy: a replaced member is a new value, so
  // the source event's payload stays untouched.
  let data = original.copy()
  let mut changed = false
  if event.type_ == "compaction/summary" {
    let summary = migrate_v3_content_raise(
      data.get("summary"),
      subject + ".summary",
    )
    if data.get("summary") != Some(Json::array(summary)) {
      data["summary"] = Json::array(summary)
      changed = true
    }
    if data.contains("rawOutput") {
      let raw_output = migrate_v3_content_raise(
        data.get("rawOutput"),
        subject + ".rawOutput",
      )
      if data.get("rawOutput") != Some(Json::array(raw_output)) {
        data["rawOutput"] = Json::array(raw_output)
        changed = true
      }
    }
  } else if event.type_ == "tool/ptc-dispatch" {
    let content = migrate_v3_content_raise(
      data.get("content"),
      subject + ".content",
    )
    if data.get("content") != Some(Json::array(content)) {
      data["content"] = Json::array(content)
      changed = true
    }
  } else if event.type_ == "team/message/queued" {
    match json_object_or_none(data.get("message").unwrap_or(Json::null())) {
      Some(message) => {
        let converted = migrate_v3_message_raise(message, subject)
        if converted != message {
          data["message"] = Json::object(converted)
          changed = true
        }
      }
      None => ()
    }
  }
  if event.type_ == "request/header" {
    match json_object_or_none(data.get("header").unwrap_or(Json::null())) {
      Some(header) =>
        match header.get("tools") {
          Some(Array(tools)) =>
            for index, tool in tools {
              match json_object_or_none(tool) {
                Some(record) =>
                  if record.contains("deferLoading") {
                    raise Unsupported(
                      subject +
                      ".header.tools[" +
                      index.to_string() +
                      "] contains deferLoading, which is only defined in V4",
                    )
                  }
                None => ()
              }
            }
          _ => ()
        }
      None => ()
    }
  }
  if (event.type_ == "assistant/message" || event.type_ == "assistant/attempt") &&
    data.get("stream") is Some(Array(_)) {
    let stream = match data.get("stream") {
      Some(Array(stream)) => stream
      _ => []
    }
    let converted : Array[Json] = []
    let mut stream_changed = false
    for index, entry in stream {
      match json_object_or_none(entry) {
        Some(record) =>
          if record.get("type") == Some(Json::string("chunk")) {
            let original_chunk = record.get("chunk").unwrap_or(Json::null())
            let chunk = migrate_v3_chunk_raise(
              original_chunk,
              subject + ".stream[" + index.to_string() + "]",
            )
            if chunk == original_chunk {
              converted.push(entry)
            } else {
              stream_changed = true
              converted.push(
                Json::object(json_record_with(record, "chunk", chunk)),
              )
            }
          } else {
            converted.push(entry)
          }
        None => converted.push(entry)
      }
    }
    if stream_changed {
      data["stream"] = Json::array(converted)
      changed = true
    }
  }
  if changed {
    { ..mapped, data: Json::object(data), }
  } else {
    mapped
  }
}
