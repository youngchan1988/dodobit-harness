// Compatibility surface for the message JSON codec.
//
// The codec itself lives in `llm/message_json.mbt`, next to the vocabulary it
// encodes. This file keeps the names `agent-loop` already published — the
// inbox projection and the turn-boundary recovery path call them — as thin
// delegations, so moving the implementation does not change this package's
// public shape.
//
// The four JSON readers below stay here because `inbox.mbt` reads its own fold
// state with them; they are the same `typeof`-shaped tests the moved codec
// uses, kept private to this package.

///|
/// The object payload of one JSON value, when it is an object.
fn as_object(value : Json) -> Map[String, Json]? {
  match value {
    Object(entries) => Some(entries)
    _ => None
  }
}

///|
/// The array payload of one JSON value, when it is an array.
fn as_array(value : Json) -> Array[Json]? {
  match value {
    Array(items) => Some(items)
    _ => None
  }
}

///|
/// The string payload of one JSON value, when it is a string.
fn as_string(value : Json) -> String? {
  match value {
    String(text) => Some(text)
    _ => None
  }
}

///|
/// The numeric payload of one JSON value, when it is a number.
fn as_number(value : Json) -> Double? {
  match value {
    Number(number, ..) => Some(number)
    _ => None
  }
}

///|
/// Project one image attachment reference into JSON.
pub fn image_attachment_to_json(attachment : @llm.ImageAttachmentRef) -> Json {
  @llm.image_attachment_to_json(attachment)
}

///|
/// Read one image attachment reference back out of JSON.
pub fn image_attachment_from_json(value : Json) -> @llm.ImageAttachmentRef? {
  @llm.image_attachment_from_json(value)
}

///|
/// Project one file attachment reference into JSON.
pub fn file_attachment_to_json(attachment : @llm.FileAttachmentRef) -> Json {
  @llm.file_attachment_to_json(attachment)
}

///|
/// Read one file attachment reference back out of JSON.
pub fn file_attachment_from_json(value : Json) -> @llm.FileAttachmentRef? {
  @llm.file_attachment_from_json(value)
}

///|
/// Project one content block into the TS wire shape.
pub fn content_block_to_json(block : @llm.ContentBlock) -> Json {
  @llm.content_block_to_json(block)
}

///|
/// Read one content block back out of the TS wire shape.
pub fn content_block_from_json(value : Json) -> @llm.ContentBlock? {
  @llm.content_block_from_json(value)
}

///|
/// Project a block list into a JSON array.
pub fn content_blocks_to_json_list(
  blocks : Array[@llm.ContentBlock],
) -> Array[Json] {
  @llm.content_blocks_to_json_list(blocks)
}

///|
/// Read a JSON array back into a block list.
pub fn content_blocks_from_json_list(
  values : Array[Json],
) -> Array[@llm.ContentBlock]? {
  @llm.content_blocks_from_json_list(values)
}

///|
/// Project one message source into JSON.
pub fn message_source_to_json(source : @llm.MessageSource) -> Json {
  @llm.message_source_to_json(source)
}

///|
/// Read one message source back out of JSON.
pub fn message_source_from_json(value : Json) -> @llm.MessageSource? {
  @llm.message_source_from_json(value)
}

///|
/// Project one message into JSON.
pub fn message_to_json(message : @llm.Message) -> Json {
  @llm.message_to_json(message)
}

///|
/// Read one message back out of JSON.
pub fn message_from_json(value : Json) -> @llm.Message? {
  @llm.message_from_json(value)
}

///|
/// Project a message list into a JSON array.
pub fn messages_to_json(messages : Array[@llm.Message]) -> Array[Json] {
  @llm.messages_to_json(messages)
}

///|
/// Read a JSON array back into a message list.
pub fn messages_from_json(values : Array[Json]) -> Array[@llm.Message]? {
  @llm.messages_from_json(values)
}
