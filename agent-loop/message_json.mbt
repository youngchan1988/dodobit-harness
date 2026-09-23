// The lossless JSON codec the inbox projection's fold state needs.
//
// TS has no counterpart module. `inbox.ts:57-63` says why the inbox projection
// needs none there: "The wire value is the fold state itself: every pending
// message already round-trips the session log as lossless JSON." A TS
// `Message` IS a JSON object, so `z.custom<UserMessage>()` is a pass-through
// and `view` is the identity.
//
// The port's `@llm.Message` is a closed enum/struct vocabulary that derives
// `Eq` and `Debug` and nothing else (`llm/types.mbt`), while the projection
// register's state domain is `Json` (`session_projection/types.mbt`). The two
// casts TS performs for free therefore have to be written out, and that is all
// this module is.
//
// # Where this codec belongs, and why it lives here
//
// `tools/fixture.mbt` already carries a private `content_block_to_json` /
// `content_block_from_json` pair for the same reason, and its file header
// states the destination outright: "A content codec belongs with `llm`'s block
// vocabulary, not here: when it lands, it should replace both functions." This
// stage does not land that codec, because `llm/` is stage 1's delivered
// package and widening its published surface is not stage 11's to do. It
// lives in `agent-loop/` instead, its only consumer, and the block encoding
// below is byte-for-byte the one `tools/fixture.mbt` writes — `type`, `text`,
// `attachment`, `offloaded`, `id`, `name`, `arguments`, `toolCallId`,
// `content`, `isError`, with `offloaded` and `isError` written only in the true
// case. When the extraction happens, `message_json.mbt` and the fixture's two
// private functions collapse into it.
//
// # What the encoding preserves
//
// Every field of every variant is written and read back, including the
// message identity (`inbox.ts:47` keys duplicate detection on it) and the
// optional attachment name. What it does NOT preserve is a value the port
// cannot hold in the first place: `MessageSource.Model`'s replay state is
// `String?` here (`llm/types.mbt`) where TS carries arbitrary lossless JSON, so
// the codec stores it as a JSON string, which is exactly the port's domain.

///|
/// The object payload of one JSON value, when it is an object.
///
/// `moonbitlang/core/json`'s `as_object` and its siblings are deprecated in
/// favour of pattern matching; these four keep the call sites reading the way
/// the TS source's `typeof` tests do. They are the same four helpers
/// `tools/json_schema.mbt` carries, private there and private here.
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
/// Render one attachment media type back to its enum member. The inverse of
/// `@llm.image_media_type_name`; identical to `tools/fixture.mbt`'s private
/// counterpart, for the reason the module header gives.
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
/// Read one boolean field, absent-means-false — the shape an optional-in-TS
/// `true`-only flag round-trips as.
fn bool_field(fields : Map[String, Json], key : String) -> Bool {
  match fields.get(key) {
    Some(value) =>
      match value {
        True => true
        _ => false
      }
    None => false
  }
}

///|
/// Project one image attachment reference into JSON. Field names follow
/// `llm/types.mbt` because the TS reference type comes from
/// `@deepseek-ai/dsh-attachment`, which is not ported — the same call
/// `tools/fixture.mbt` made.
pub fn image_attachment_to_json(attachment : @llm.ImageAttachmentRef) -> Json {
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
pub fn image_attachment_from_json(value : Json) -> @llm.ImageAttachmentRef? {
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
/// Project one file attachment reference into JSON.
pub fn file_attachment_to_json(attachment : @llm.FileAttachmentRef) -> Json {
  Json::object({
    "attachment_id": Json::string(attachment.attachment_id),
    "name": Json::string(attachment.name),
    "bytes": Json::number(attachment.bytes.to_double()),
  })
}

///|
/// Read one file attachment reference back out of JSON.
pub fn file_attachment_from_json(value : Json) -> @llm.FileAttachmentRef? {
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
/// Project one content block into the TS wire shape. Source: the
/// `ContentBlockMap` field names at `packages/llm/llm/src/types.ts:61-119`.
pub fn content_block_to_json(block : @llm.ContentBlock) -> Json {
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
/// Read one content block back out of the TS wire shape.
pub fn content_block_from_json(value : Json) -> @llm.ContentBlock? {
  match as_object(value) {
    None => None
    Some(fields) =>
      match fields.get("type").bind(as_string) {
        None => None
        Some(tag) =>
          match tag {
            "text" =>
              fields
              .get("text")
              .bind(as_string)
              .map(text => @llm.Text({ text, }))
            "reasoning" =>
              fields
              .get("text")
              .bind(as_string)
              .map(text => @llm.Reasoning({ text, }))
            "image" =>
              match fields.get("attachment").bind(image_attachment_from_json) {
                None => None
                Some(attachment) =>
                  Some(
                    @llm.Image({
                      attachment,
                      offloaded: bool_field(fields, "offloaded"),
                    }),
                  )
              }
            "file" =>
              match fields.get("attachment").bind(file_attachment_from_json) {
                None => None
                Some(attachment) => Some(@llm.File({ attachment, }))
              }
            "tool-call" =>
              match
                (
                  fields.get("id").bind(as_string),
                  fields.get("name").bind(as_string),
                  fields.get("arguments").bind(as_string),
                ) {
                (Some(id), Some(name), Some(arguments)) =>
                  Some(
                    @llm.ToolCall({
                      id: @llm.tool_call_id(id),
                      name,
                      arguments,
                    }),
                  )
                _ => None
              }
            "tool-result" =>
              match
                (
                  fields.get("toolCallId").bind(as_string),
                  fields
                  .get("content")
                  .bind(as_array)
                  .bind(content_blocks_from_json_list),
                ) {
                (Some(call_id), Some(content)) =>
                  Some(
                    @llm.ToolResult({
                      tool_call_id: @llm.tool_call_id(call_id),
                      content,
                      is_error: bool_field(fields, "isError"),
                    }),
                  )
                _ => None
              }
            _ => None
          }
      }
  }
}

///|
/// Project a block list into a JSON array.
pub fn content_blocks_to_json_list(
  blocks : Array[@llm.ContentBlock],
) -> Array[Json] {
  let encoded : Array[Json] = []
  for block in blocks {
    encoded.push(content_block_to_json(block))
  }
  encoded
}

///|
/// Read a JSON array back into a block list, or `None` when any element is
/// unreadable — a partially decoded content list is never a valid message.
pub fn content_blocks_from_json_list(
  values : Array[Json],
) -> Array[@llm.ContentBlock]? {
  let blocks : Array[@llm.ContentBlock] = []
  for value in values {
    match content_block_from_json(value) {
      Some(block) => blocks.push(block)
      None => return None
    }
  }
  Some(blocks)
}

///|
/// Project one context-form declaration into the fields it adds to a source
/// object. `Undeclared` adds none, which is what TS's `form?: never` means.
///
/// The shape is TS's `ContextFormed` (`message.ts:87-104`): a flat `form` tag
/// beside the fields that form requires — `sections` for `snapshot`, `summary`
/// for `notice`. Flat matters: `plugin_message` round trips through the inbox
/// fold state, and a nested writer would refuse every snapshot-form message the
/// runtime-context projection itself produces.
fn context_form_fields(form : @llm.ContextForm) -> Array[(String, Json)] {
  match form {
    Undeclared => []
    Instructions => [("form", Json::string("instructions"))]
    Catalog => [("form", Json::string("catalog"))]
    Snapshot(sections) => {
      let encoded : Array[Json] = []
      for section in sections {
        encoded.push(
          Json::object({
            "name": Json::string(section.name),
            "text": Json::string(section.text),
          }),
        )
      }
      [("form", Json::string("snapshot")), ("sections", Json::array(encoded))]
    }
    Notice(summary) =>
      [("form", Json::string("notice")), ("summary", Json::string(summary))]
    Relay => [("form", Json::string("relay"))]
    Recall => [("form", Json::string("recall"))]
  }
}

///|
/// Read one context-form declaration, absent-means-`Undeclared`.
fn context_form_from_json(fields : Map[String, Json]) -> @llm.ContextForm? {
  match fields.get("form") {
    None => Some(@llm.Undeclared)
    Some(value) =>
      match as_string(value) {
        None => None
        Some(tag) =>
          match tag {
            "instructions" => Some(@llm.Instructions)
            "catalog" => Some(@llm.Catalog)
            "snapshot" =>
              match fields.get("sections").map(as_array) {
                None | Some(None) => None
                Some(Some(sections)) => {
                  let decoded : Array[@llm.ContextSnapshotSection] = []
                  for section in sections {
                    match as_object(section) {
                      Some(entry) =>
                        match
                          (
                            entry.get("name").bind(as_string),
                            entry.get("text").bind(as_string),
                          ) {
                          (Some(name), Some(text)) =>
                            decoded.push({ name, text, })
                          _ => return None
                        }
                      None => return None
                    }
                  }
                  Some(@llm.Snapshot(decoded))
                }
              }
            "notice" =>
              match fields.get("summary").bind(as_string) {
                Some(summary) => Some(@llm.Notice(summary))
                None => None
              }
            "relay" => Some(@llm.Relay)
            "recall" => Some(@llm.Recall)
            _ => None
          }
      }
  }
}

///|
/// Project one message source into JSON. Source: the `MessageSourceMap` field
/// names at `packages/llm/llm/src/message.ts:104-138`.
pub fn message_source_to_json(source : @llm.MessageSource) -> Json {
  match source {
    User => Json::object({ "kind": Json::string("user") })
    Plugin(plugin, form) => {
      let fields : Map[String, Json] = Map([])
      fields["kind"] = Json::string("plugin")
      fields["plugin"] = Json::string(plugin)
      for entry in context_form_fields(form) {
        fields[entry.0] = entry.1
      }
      Json::object(fields)
    }
    Model(provider, model, replay_state) => {
      let fields : Map[String, Json] = Map([])
      fields["kind"] = Json::string("model")
      fields["provider"] = Json::string(provider)
      fields["model"] = Json::string(model)
      match replay_state {
        Some(state) => fields["replayState"] = Json::string(state)
        None => ()
      }
      Json::object(fields)
    }
    Tool(call_id) =>
      Json::object({
        "kind": Json::string("tool"),
        "callId": Json::string(call_id.value),
      })
  }
}

///|
/// Read one message source back out of JSON.
pub fn message_source_from_json(value : Json) -> @llm.MessageSource? {
  match as_object(value) {
    None => None
    Some(fields) =>
      match fields.get("kind").bind(as_string) {
        None => None
        Some(kind) =>
          match kind {
            "user" => Some(@llm.User)
            "plugin" =>
              match
                (
                  fields.get("plugin").bind(as_string),
                  context_form_from_json(fields),
                ) {
                (Some(plugin), Some(form)) => Some(@llm.Plugin(plugin, form))
                _ => None
              }
            "model" =>
              match
                (
                  fields.get("provider").bind(as_string),
                  fields.get("model").bind(as_string),
                ) {
                (Some(provider), Some(model)) =>
                  Some(
                    @llm.Model(
                      provider,
                      model,
                      fields.get("replayState").bind(as_string),
                    ),
                  )
                _ => None
              }
            "tool" =>
              fields
              .get("callId")
              .bind(as_string)
              .map(call_id => @llm.Tool(@llm.tool_call_id(call_id)))
            _ => None
          }
      }
  }
}

///|
/// Project one message into JSON: identity, role, content, and source.
/// Source: the `Message` shape at `packages/llm/llm/src/message.ts:140-150`.
pub fn message_to_json(message : @llm.Message) -> Json {
  Json::object({
    "id": Json::string(message.id.value),
    "role": Json::string(
      match message.role {
        System => "system"
        User => "user"
        Assistant => "assistant"
      },
    ),
    "content": Json::array(content_blocks_to_json_list(message.content)),
    "source": message_source_to_json(message.source),
  })
}

///|
/// Read one message back out of JSON. `None` when any field is missing or
/// unreadable, so a corrupt fold state is rejected rather than half-read.
pub fn message_from_json(value : Json) -> @llm.Message? {
  match as_object(value) {
    None => None
    Some(fields) => {
      let id = fields.get("id").bind(as_string)
      let role = match fields.get("role").bind(as_string) {
        Some("system") => Some(@llm.System)
        Some("user") => Some(@llm.User)
        Some("assistant") => Some(@llm.Assistant)
        _ => None
      }
      let content = match fields.get("content").map(as_array) {
        None | Some(None) => None
        Some(Some(blocks)) => content_blocks_from_json_list(blocks)
      }
      let source = fields.get("source").bind(message_source_from_json)
      match (id, role, content, source) {
        (Some(id), Some(role), Some(content), Some(source)) =>
          Some({ id: @llm.message_id(id), role, content, source, })
        _ => None
      }
    }
  }
}

///|
/// Project a message list into a JSON array.
pub fn messages_to_json(messages : Array[@llm.Message]) -> Array[Json] {
  let encoded : Array[Json] = []
  for message in messages {
    encoded.push(message_to_json(message))
  }
  encoded
}

///|
/// Read a JSON array back into a message list, or `None` when any element is
/// unreadable.
pub fn messages_from_json(values : Array[Json]) -> Array[@llm.Message]? {
  let messages : Array[@llm.Message] = []
  for value in values {
    match message_from_json(value) {
      Some(message) => messages.push(message)
      None => return None
    }
  }
  Some(messages)
}
