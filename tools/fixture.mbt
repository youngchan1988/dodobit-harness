// Canonical tool-definition fixtures for repository tests.
//
// Ported from deepseek-harness `packages/core/tools/src/testing.ts` (42 lines).
//
// Deviations from the TS source, all deliberate:
//
// - `CONTENT_VALUE_SCHEMA` is kept verbatim — `{ type: 'array', items: { type:
//   'json' } }` — but the identity cast that made the fixture one line is not
//   free here. `testing.ts:36` and `:39` cast with `as unknown as
//   ContentBlock[]` / `as unknown as JsonValue[]`, which works because a TS
//   `ContentBlock` *is* a JSON object (`ContentBlockMap` in
//   `packages/llm/llm/src/types.ts:125`). The port's `ContentBlock`
//   (`llm/types.mbt`) is a closed enum deriving `Eq, Debug` and nothing else,
//   and no stage of this port has added a `ContentBlock` JSON codec, so the two
//   projections below are an explicit encode/decode pair standing in for the
//   cast.
// - The block field names are the TS wire names from `ContentBlockMap`
//   (`types.ts:61-119`): `type`, `text`, `attachment`, `offloaded`, `id`,
//   `name`, `arguments`, `toolCallId`, `content`, `isError`. The two attachment
//   references have no TS wire shape available to this stage — they come from
//   `@deepseek-ai/dsh-attachment`, which is not ported — so their fields use the
//   names `llm/types.mbt` already gives them, and the media type uses the
//   existing `image_media_type_name` MIME rendering with a reverse match. A
//   content codec belongs with `llm`'s block vocabulary, not here: when it
//   lands, it should replace both functions.
// - Optional-in-TS fields stay optional on the wire: `offloaded` and `isError`
//   are written only in the true case and read back as absent-means-false, which
//   is what `offloaded?: true` and `isError?: boolean` mean. `ContentBlock`'s
//   `is_error` is not optional in the port, so this keeps the round trip
//   lossless rather than emitting a field the TS shape would not.
// - `ContentToolFixtureOptions` omits `output` and `execute` from
//   `DefineToolOptions` and supplies both, exactly as the TS
//   `Omit<DefineToolOptions<...>, 'output' | 'execute'>` does; with no
//   structural typing to express the `Omit`, the port spells the remaining
//   fields out. Its `execute` returns the content array rather than a promise
//   of one.

///|
/// The fixture's canonical value schema: an array of unconstrained JSON, so the
/// content array is admissible whatever its blocks hold.
/// Source: `testing.ts:9` `CONTENT_VALUE_SCHEMA`.
let content_value_schema : Json = Json::object({
  "type": Json::string("array"),
  "items": Json::object({ "type": Json::string("json") }),
})

///|
/// Render one attachment media type back to its enum member.
///
/// The inverse of `@llm.image_media_type_name`; the TS fixture has no
/// counterpart because it never round-trips a block.
fn image_media_type_of(name : String) -> @llm.ImageMediaType? {
  match name {
    "image/png" => Some(@llm.Png)
    "image/jpeg" => Some(@llm.Jpeg)
    "image/webp" => Some(@llm.Webp)
    "image/gif" => Some(@llm.Gif)
    _ => None
  }
}

///|
/// Project one image attachment reference into JSON.
fn image_attachment_to_json(attachment : @llm.ImageAttachmentRef) -> Json {
  let fields : Map[String, Json] = Map([])
  fields["attachment_id"] = Json::string(attachment.attachment_id)
  fields["media_type"] = Json::string(
    @llm.image_media_type_name(attachment.media_type),
  )
  fields["bytes"] = Json::number(attachment.bytes.to_double())
  fields["width"] = Json::number(attachment.width.to_double())
  fields["height"] = Json::number(attachment.height.to_double())
  match attachment.name {
    Some(name) => fields["name"] = Json::string(name)
    None => ()
  }
  Json::object(fields)
}

///|
/// Read one image attachment reference back out of JSON.
fn image_attachment_from_json(value : Json) -> @llm.ImageAttachmentRef? {
  match as_object(value) {
    None => None
    Some(fields) => {
      let attachment_id = fields.get("attachment_id").bind(as_string)
      let media_type = match fields.get("media_type").bind(as_string) {
        Some(name) => image_media_type_of(name)
        None => None
      }
      let bytes = int_field(fields, "bytes")
      let width = int_field(fields, "width")
      let height = int_field(fields, "height")
      match (attachment_id, media_type, bytes, width, height) {
        (
          Some(attachment_id),
          Some(media_type),
          Some(bytes),
          Some(width),
          Some(height),
        ) =>
          Some({
            attachment_id,
            media_type,
            bytes,
            width,
            height,
            name: fields.get("name").bind(as_string),
          })
        _ => None
      }
    }
  }
}

///|
/// Read one integer-encoded JSON number field.
fn int_field(fields : Map[String, Json], key : String) -> Int? {
  match fields.get(key) {
    Some(value) =>
      match as_number(value) {
        Some(number) => Some(number.to_int())
        None => None
      }
    None => None
  }
}

///|
/// Project one file attachment reference into JSON.
fn file_attachment_to_json(attachment : @llm.FileAttachmentRef) -> Json {
  Json::object({
    "attachment_id": Json::string(attachment.attachment_id),
    "name": Json::string(attachment.name),
    "bytes": Json::number(attachment.bytes.to_double()),
  })
}

///|
/// Read one file attachment reference back out of JSON.
fn file_attachment_from_json(value : Json) -> @llm.FileAttachmentRef? {
  match as_object(value) {
    None => None
    Some(fields) => {
      let attachment_id = fields.get("attachment_id").bind(as_string)
      let name = fields.get("name").bind(as_string)
      let bytes = int_field(fields, "bytes")
      match (attachment_id, name, bytes) {
        (Some(attachment_id), Some(name), Some(bytes)) =>
          Some({ attachment_id, name, bytes, })
        _ => None
      }
    }
  }
}

///|
/// Project one content block into the JSON value the fixture's output schema
/// admits. Source: `testing.ts:36` — the `value as unknown as ContentBlock[]`
/// cast reads back what this writes.
fn content_block_to_json(block : @llm.ContentBlock) -> Json {
  match block {
    Text(text) =>
      Json::object({
        "type": Json::string("text"),
        "text": Json::string(text.text),
      })
    Reasoning(reasoning) =>
      Json::object({
        "type": Json::string("reasoning"),
        "text": Json::string(reasoning.text),
      })
    Image(image) => {
      let fields : Map[String, Json] = Map([])
      fields["type"] = Json::string("image")
      fields["attachment"] = image_attachment_to_json(image.attachment)
      if image.offloaded {
        fields["offloaded"] = Json::boolean(true)
      }
      Json::object(fields)
    }
    File(file) =>
      Json::object({
        "type": Json::string("file"),
        "attachment": file_attachment_to_json(file.attachment),
      })
    ToolCall(call) =>
      Json::object({
        "type": Json::string("tool-call"),
        "id": Json::string(call.id.value),
        "name": Json::string(call.name),
        "arguments": Json::string(call.arguments),
      })
    ToolResult(result) => {
      let fields : Map[String, Json] = Map([])
      fields["type"] = Json::string("tool-result")
      fields["toolCallId"] = Json::string(result.tool_call_id.value)
      fields["content"] = Json::array(
        content_blocks_to_json_list(result.content),
      )
      if result.is_error {
        fields["isError"] = Json::boolean(true)
      }
      Json::object(fields)
    }
  }
}

///|
/// Project a content array into its JSON list.
fn content_blocks_to_json_list(
  blocks : Array[@llm.ContentBlock],
) -> Array[Json] {
  let encoded : Array[Json] = []
  for block in blocks {
    encoded.push(content_block_to_json(block))
  }
  encoded
}

///|
/// Read one content block back out of JSON.
///
/// `None` for a shape this codec does not produce, which the fixture's `render`
/// turns into an empty content list rather than a crash: the TS cast would have
/// returned the malformed value as a `ContentBlock[]` and let the consumer fail
/// on it, and neither behavior is reachable from the fixture's own `execute`.
fn content_block_from_json(value : Json) -> @llm.ContentBlock? {
  match as_object(value) {
    None => None
    Some(fields) =>
      match fields.get("type").bind(as_string) {
        Some("text") =>
          match fields.get("text").bind(as_string) {
            Some(text) => Some(@llm.Text({ text, }))
            None => None
          }
        Some("reasoning") =>
          match fields.get("text").bind(as_string) {
            Some(text) => Some(@llm.Reasoning({ text, }))
            None => None
          }
        Some("image") =>
          match fields.get("attachment").bind(image_attachment_from_json) {
            Some(attachment) =>
              Some(
                @llm.Image({
                  attachment,
                  offloaded: match fields.get("offloaded") {
                    Some(True) => true
                    _ => false
                  },
                }),
              )
            None => None
          }
        Some("file") =>
          match fields.get("attachment").bind(file_attachment_from_json) {
            Some(attachment) => Some(@llm.File({ attachment, }))
            None => None
          }
        Some("tool-call") => {
          let id = fields.get("id").bind(as_string)
          let name = fields.get("name").bind(as_string)
          let arguments = fields.get("arguments").bind(as_string)
          match (id, name, arguments) {
            (Some(id), Some(name), Some(arguments)) =>
              Some(
                @llm.ToolCall({ id: @llm.tool_call_id(id), name, arguments, }),
              )
            _ => None
          }
        }
        Some("tool-result") => {
          let id = fields.get("toolCallId").bind(as_string)
          let content = match fields.get("content").bind(as_array) {
            Some(items) => content_blocks_from_json_list(items)
            None => None
          }
          match (id, content) {
            (Some(id), Some(content)) =>
              Some(
                @llm.ToolResult({
                  tool_call_id: @llm.tool_call_id(id),
                  content,
                  is_error: match fields.get("isError") {
                    Some(True) => true
                    _ => false
                  },
                }),
              )
            _ => None
          }
        }
        _ => None
      }
  }
}

///|
/// Read a content array back out of JSON; `None` if any element is malformed.
fn content_blocks_from_json_list(
  items : Array[Json],
) -> Array[@llm.ContentBlock]? {
  let blocks : Array[@llm.ContentBlock] = []
  for item in items {
    match content_block_from_json(item) {
      Some(block) => blocks.push(block)
      None => return None
    }
  }
  Some(blocks)
}

///|
/// Read a content array back out of JSON, dropping anything malformed.
fn content_blocks_from_json(value : Json) -> Array[@llm.ContentBlock] {
  match as_array(value) {
    Some(items) =>
      match content_blocks_from_json_list(items) {
        Some(blocks) => blocks
        None => []
      }
    None => []
  }
}

///|
/// Options for a fixture whose canonical value is its rendered content array.
/// Source: `testing.ts:12` `ContentToolFixtureOptions`.
pub(all) struct ContentToolFixtureOptions {
  name : String
  description : String
  parameters : Json
  timeout_ms : Int?
  is_concurrency_safe : ((Json) -> Bool)?
  /// Pure pending-state presenter, validated softly. Part of the fixture for
  /// the same reason as the options it mirrors: `Omit<DefineToolOptions, ...>`
  /// keeps it, and the presentation suite drives it through this entry point.
  present_call : ((Json) -> ToolCallView?)?
  /// Pure completed-state presenter, validated softly.
  present_result : ((Json, ToolResult) -> ToolResultView?)?
  /// Synchronous last-mile content transform, snapshotted when the call starts.
  finalize_content : ContentFinalizer?
  /// Produce the fixture's content blocks as its canonical test value.
  execute : (Json, ToolRunContext) -> Array[@llm.ContentBlock] raise Error
}

///|
/// Define a test fixture that deliberately uses its content blocks as the
/// canonical JSON value. Product tools must declare domain-owned DTOs instead.
/// Source: `testing.ts:27` `defineContentToolFixture`.
pub fn define_content_tool_fixture(
  options : ContentToolFixtureOptions,
) -> ToolDefinition raise Error {
  let user_execute = options.execute
  let execute = fn(args : Json, exec : ToolRunContext) -> Json raise Error {
    Json::array(content_blocks_to_json_list(user_execute(args, exec)))
  }
  let render : (Json, Json) -> Array[@llm.ContentBlock] = fn(_args, value) {
    content_blocks_from_json(value)
  }
  define_tool({
    name: options.name,
    description: options.description,
    parameters: options.parameters,
    output: { schema: content_value_schema, render, presentation_meta: None, },
    timeout_ms: options.timeout_ms,
    is_concurrency_safe: options.is_concurrency_safe,
    present_call: options.present_call,
    present_result: options.present_result,
    finalize_content: options.finalize_content,
    execute,
  })
}
