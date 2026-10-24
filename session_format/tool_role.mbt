// First-class tool-role messages in the v4 representation.
//
// Ported from deepseek-harness
// `packages/session/session-format-v3-to-v4/src/tool-role.ts`, specifically the
// lift half (the native `assertV4ToolResultMessage` admission belongs to the
// v4 admission stage that calls it).
//
// Deviations from the TS source, all deliberate:
// - The record is built from a `Map`, so the release order of the lifted
//   members is the order they are inserted here. JSON object equality does not
//   depend on that order, and the v4 writer encodes through the same map, so
//   only readability is affected.
// - TS compares `wrapper['toolCallId'] !== callId` with `!==`, which also
//   distinguishes numbers from strings. The port compares the JSON values, so
//   a non-string `toolCallId` never equals the string call id.

///|
/// Message members the lift interprets; everything else is an extension field.
/// Source: `tool-role.ts:8` `MESSAGE_FIELDS`.
let tool_result_message_fields : Array[String] = [
  "id", "role", "source", "content",
]

///|
/// Wrapper members the lift interprets; everything else is an extension field.
/// Source: `tool-role.ts:7` `WRAPPER_FIELDS`.
let tool_result_wrapper_fields : Array[String] = [
  "type", "toolCallId", "content", "isError",
]

///|
/// Copy one record's uninterpreted members under a `plugin:<owner>:` prefix.
/// Source: `tool-role.ts:12` `extensionFields`.
fn collect_extension_fields(
  value : Map[String, Json],
  fields : Array[String],
  owner : String,
  target : Map[String, Json],
) -> Unit {
  for key, field in value {
    if !fields.contains(key) {
      target["plugin:" + owner + ":" + key] = field
    }
  }
}

///|
/// Require the lifted result's interpreted content.
/// Source: `tool-role.ts:20` `resultContent`.
fn tool_result_content_raise(
  value : Json?,
  subject : String,
) -> Array[Json] raise SessionFormatError {
  let blocks = match value {
    Some(Array(blocks)) => blocks
    _ => raise Invalid(subject + " tool-result content must be an array")
  }
  for block in blocks {
    match json_object_or_none(block) {
      Some(record) =>
        if record.get("type") == Some(Json::string("tool-result")) {
          raise Unsupported(
            subject +
            " contains a nested tool-result unsupported by this converter",
          )
        }
      None => ()
    }
  }
  blocks
}

///|
/// Lift one released-v3 wrapper tool/result row into the first-class v4
/// message. Source: `tool-role.ts:44` `liftToolResult`.
///
/// The wrapper is validated before it is dropped, so malformed historical
/// content is rejected instead of silently truncated.
pub fn lift_tool_result(
  event : SessionFormatEvent,
) -> Result[SessionFormatEvent, SessionFormatError] {
  Ok(lift_tool_result_raise(event)) catch {
    error => Err(error)
  }
}

///|
/// The raising body of `lift_tool_result`.
fn lift_tool_result_raise(
  event : SessionFormatEvent,
) -> SessionFormatEvent raise SessionFormatError {
  if event.type_ != "tool/result" {
    return event
  }
  let data = match json_object_or_none(event.data) {
    Some(data) => data
    None => return event
  }
  let message = match
    json_object_or_none(data.get("message").unwrap_or(Json::null())) {
    Some(message) => message
    None => return event
  }
  if message.get("role") != Some(Json::string("user")) {
    return event
  }
  let subject = "format v3 " + event.type_ + " at seq " + event.seq.to_string()
  let source = json_object_or_none(
    message.get("source").unwrap_or(Json::null()),
  )
  let call_id = match source {
    Some(source) =>
      json_string_or_none(source.get("callId").unwrap_or(Json::null()))
    None => None
  }
  let content = match message.get("content") {
    Some(Array(content)) => content
    _ => []
  }
  let wrapper = if content.length() == 1 {
    json_object_or_none(content[0])
  } else {
    None
  }
  let id = match message.get("id") {
    Some(String(id)) => id
    _ => ""
  }
  let call_id_value = match call_id {
    Some(call_id) => call_id
    None => ""
  }
  let wrapper_record = match wrapper {
    Some(wrapper) => wrapper
    None =>
      raise Invalid(
        subject +
        " requires exactly one tool-result wrapper matching its tool source",
      )
  }
  let source_kind = match source {
    Some(source) => source.get("kind")
    None => None
  }
  let matches = id.length() > 0 &&
    source_kind == Some(Json::string("tool")) &&
    call_id_value.length() > 0 &&
    wrapper_record.get("type") == Some(Json::string("tool-result")) &&
    wrapper_record.get("toolCallId") == Some(Json::string(call_id_value))
  if !matches {
    raise Invalid(
      subject +
      " requires exactly one tool-result wrapper matching its tool source",
    )
  }
  let is_error = match wrapper_record.get("isError") {
    None => None
    Some(True) => Some(true)
    Some(False) => Some(false)
    Some(_) => raise Invalid(subject + " tool-result isError must be boolean")
  }
  let result_content = tool_result_content_raise(
    wrapper_record.get("content"),
    subject,
  )
  let target : Map[String, Json] = Map([])
  target["role"] = Json::string("tool")
  target["source"] = message.get("source").unwrap_or(Json::null())
  target["toolCallId"] = Json::string(call_id_value)
  target["content"] = Json::array(result_content)
  match is_error {
    Some(flag) => target["isError"] = Json::boolean(flag)
    None => ()
  }
  target["id"] = Json::string(id)
  collect_extension_fields(
    message, tool_result_message_fields, "message", target,
  )
  collect_extension_fields(
    wrapper_record, tool_result_wrapper_fields, "result", target,
  )
  {
    ..event,
    data: Json::object(json_record_with(data, "message", Json::object(target))),
  }
}
