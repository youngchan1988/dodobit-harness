// The lossless JSON codec the inbox projection's fold state needs.
//
// TS has no counterpart module. `inbox.ts:57-63` says why the inbox projection
// needs none there: "The wire value is the fold state itself: every pending
// message already round-trips the session log as lossless JSON." A TS
// `Message` IS a JSON object, so `z.custom<UserMessage>()` is a pass-through
// and `view` is the identity.
//
// The port's `Message` is a closed enum/struct vocabulary that derives
// `Eq` and `Debug` and nothing else (`llm/types.mbt`), while the projection
// register's state domain is `Json` (`session_projection/types.mbt`). The two
// casts TS performs for free therefore have to be written out, and that is all
// this module is.
//
// # Where this codec lives
//
// The codec belongs with the vocabulary it encodes, so it lives here in
// `llm/` rather than in any one consumer. `agent-loop/message_json.mbt` keeps
// same-named thin wrappers so its published surface is unchanged;
// `session/event_json.mbt` and `tools/fixture.mbt` are the other callers.
//
// The block encoding is the one `tools/fixture.mbt` wrote privately — `type`,
// `text`, `attachment`, `offloaded`, `id`, `name`, `arguments`, `toolCallId`,
// `content`, `isError`, with `offloaded` and `isError` written only in the true
// case — and the message/source encoding is the source of truth for the
// durable Session log's message slots.
//
// # What the encoding preserves
//
// Every field of every variant is written and read back, including the
// message identity (`inbox.ts:47` keys duplicate detection on it) and the
// optional attachment name. What it does NOT preserve is a value the port
// cannot hold in the first place: `MessageSource.Model`'s replay state is
// `String?` here (`llm/types.mbt`) where TS carries arbitrary lossless JSON, so
// the codec stores it as a JSON string, which is exactly the port's domain.
//
// The 0.2.3-alpha.2 sync added `MessageSource.SystemPrompt`'s admission flags
// (`reset`, `complete`) and its per-source `sections` attribution; both ride
// the durable wire because the Session log stores the source verbatim.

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
/// `image_media_type_name`; identical to `tools/fixture.mbt`'s private
/// counterpart, for the reason the module header gives.
fn image_media_type_of(name : String) -> ImageMediaType? {
  match name {
    "image/png" => Some(Png)
    "image/jpeg" => Some(Jpeg)
    "image/webp" => Some(Webp)
    "image/gif" => Some(Gif)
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
/// Read one boolean field, absent-means-`None` — the tool-role `isError`
/// wire field, which is written only in the true case.
fn optional_bool(fields : Map[String, Json], key : String) -> Bool? {
  match fields.get(key) {
    Some(value) =>
      match value {
        True => Some(true)
        False => Some(false)
        _ => None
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
/// Project one image attachment reference into JSON. Field names are the
/// durable wire spelling of `ImageAttachmentRef`
/// (`packages/attachment/attachment/src/types.ts:11`): the session log stores
/// this reference verbatim, so the snake_case member names of the MoonBit
/// record must not leak onto the wire.
pub fn image_attachment_to_json(attachment : ImageAttachmentRef) -> Json {
  let fields : Map[String, Json] = Map([])
  fields["attachmentId"] = Json::string(attachment.attachment_id)
  fields["mediaType"] = Json::string(
    image_media_type_name(attachment.media_type),
  )
  fields["bytes"] = Json::number(attachment.bytes.to_double())
  fields["width"] = Json::number(attachment.width.to_double())
  fields["height"] = Json::number(attachment.height.to_double())
  match attachment.name {
    Some(name) => fields["name"] = Json::string(name)
    None => ()
  }
  match attachment.original_dimensions {
    Some(dimensions) =>
      fields["originalDimensions"] = Json::object({
        "width": Json::number(dimensions.width.to_double()),
        "height": Json::number(dimensions.height.to_double()),
      })
    None => ()
  }
  Json::object(fields)
}

///|
/// Read one image attachment reference back out of JSON.
pub fn image_attachment_from_json(value : Json) -> ImageAttachmentRef? {
  match as_object(value) {
    None => None
    Some(fields) => {
      let attachment_id = fields.get("attachmentId").bind(as_string)
      let media_type = match fields.get("mediaType").bind(as_string) {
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
            original_dimensions: fields
            .get("originalDimensions")
            .bind(attachment_dimensions_from_json),
          })
        _ => None
      }
    }
  }
}

///|
/// Read the optional pre-normalization dimensions of one image attachment.
fn attachment_dimensions_from_json(value : Json) -> AttachmentDimensions? {
  match as_object(value) {
    None => None
    Some(fields) =>
      match (int_field(fields, "width"), int_field(fields, "height")) {
        (Some(width), Some(height)) => Some({ width, height, })
        _ => None
      }
  }
}

///|
/// Project one file attachment reference into JSON.
pub fn file_attachment_to_json(attachment : FileAttachmentRef) -> Json {
  Json::object({
    "attachmentId": Json::string(attachment.attachment_id),
    "name": Json::string(attachment.name),
    "bytes": Json::number(attachment.bytes.to_double()),
  })
}

///|
/// Read one file attachment reference back out of JSON.
pub fn file_attachment_from_json(value : Json) -> FileAttachmentRef? {
  match as_object(value) {
    None => None
    Some(fields) => {
      let attachment_id = fields.get("attachmentId").bind(as_string)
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
pub fn content_block_to_json(block : ContentBlock) -> Json {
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
    ToolAddition(tool_name) =>
      Json::object({
        "type": Json::string("tool-addition"),
        "toolName": Json::string(tool_name),
      })
    ToolRemoval(tool_name) =>
      Json::object({
        "type": Json::string("tool-removal"),
        "toolName": Json::string(tool_name),
      })
  }
}

///|
/// Read one content block back out of the TS wire shape.
pub fn content_block_from_json(value : Json) -> ContentBlock? {
  match as_object(value) {
    None => None
    Some(fields) =>
      match fields.get("type").bind(as_string) {
        None => None
        Some(tag) =>
          match tag {
            "text" =>
              fields.get("text").bind(as_string).map(text => Text({ text, }))
            "reasoning" =>
              fields
              .get("text")
              .bind(as_string)
              .map(text => Reasoning({ text, }))
            "image" =>
              match fields.get("attachment").bind(image_attachment_from_json) {
                None => None
                Some(attachment) =>
                  Some(
                    Image({
                      attachment,
                      offloaded: bool_field(fields, "offloaded"),
                    }),
                  )
              }
            "file" =>
              match fields.get("attachment").bind(file_attachment_from_json) {
                None => None
                Some(attachment) => Some(File({ attachment, }))
              }
            "tool-call" =>
              match
                (
                  fields.get("id").bind(as_string),
                  fields.get("name").bind(as_string),
                  fields.get("arguments").bind(as_string),
                ) {
                (Some(id), Some(name), Some(arguments)) =>
                  Some(ToolCall({ id: tool_call_id(id), name, arguments, }))
                _ => None
              }
            "tool-addition" =>
              fields
              .get("toolName")
              .bind(as_string)
              .map(tool_name => ToolAddition(tool_name))
            "tool-removal" =>
              fields
              .get("toolName")
              .bind(as_string)
              .map(tool_name => ToolRemoval(tool_name))
            _ => None
          }
      }
  }
}

///|
/// Project a block list into a JSON array.
pub fn content_blocks_to_json_list(blocks : Array[ContentBlock]) -> Array[Json] {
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
) -> Array[ContentBlock]? {
  let blocks : Array[ContentBlock] = []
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
fn context_form_fields(form : ContextForm) -> Array[(String, Json)] {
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
fn context_form_from_json(fields : Map[String, Json]) -> ContextForm? {
  match fields.get("form") {
    None => Some(Undeclared)
    Some(value) =>
      match as_string(value) {
        None => None
        Some(tag) =>
          match tag {
            "instructions" => Some(Instructions)
            "catalog" => Some(Catalog)
            "snapshot" =>
              match fields.get("sections").map(as_array) {
                None | Some(None) => None
                Some(Some(sections)) => {
                  let decoded : Array[ContextSnapshotSection] = []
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
                  Some(Snapshot(decoded))
                }
              }
            "notice" =>
              match fields.get("summary").bind(as_string) {
                Some(summary) => Some(Notice(summary))
                None => None
              }
            "relay" => Some(Relay)
            "recall" => Some(Recall)
            _ => None
          }
      }
  }
}

///|
/// Project one system-prompt section record into JSON. Field order and names
/// match the producer's object literal (`kind`, then `sections`, `reset`,
/// `complete` on the source; `name`, `order`, `state`, `contentIndex`,
/// `noticeIndex` on a section):
/// `SystemPromptSectionState` in `message.ts` and `admission.ts`
/// `appendSection`/`appendRetirement`.
fn system_prompt_section_to_json(section : SystemPromptSectionState) -> Json {
  let fields : Map[String, Json] = Map([])
  fields["name"] = Json::string(section.name)
  match section.state {
    Active(order, content_index) => {
      fields["order"] = Json::number(order.to_double())
      fields["state"] = Json::string("active")
      fields["contentIndex"] = Json::number(content_index.to_double())
    }
    Retired => fields["state"] = Json::string("retired")
  }
  match section.notice_index {
    Some(indexes) => {
      let encoded : Array[Json] = []
      for index in indexes {
        encoded.push(Json::number(index.to_double()))
      }
      fields["noticeIndex"] = Json::array(encoded)
    }
    None => ()
  }
  Json::object(fields)
}

///|
/// Read one system-prompt section record. An `active` section requires its
/// order and content index; a `retired` section carries no content index, so
/// one that names a `contentIndex` is refused.
fn system_prompt_section_from_json(value : Json) -> SystemPromptSectionState? {
  match as_object(value) {
    None => None
    Some(fields) => {
      let name = match fields.get("name").bind(as_string) {
        Some(name) => name
        None => return None
      }
      let notice_index : Array[Int]? = match fields.get("noticeIndex") {
        None => None
        Some(value) =>
          match as_array(value) {
            None => return None
            Some(items) => {
              let indexes : Array[Int] = []
              for item in items {
                match as_number(item) {
                  Some(number) => indexes.push(number.to_int())
                  None => return None
                }
              }
              Some(indexes)
            }
          }
      }
      let state = match fields.get("state").bind(as_string) {
        Some("active") =>
          match
            (int_field(fields, "order"), int_field(fields, "contentIndex")) {
            (Some(order), Some(content_index)) => Active(order, content_index)
            _ => return None
          }
        Some("retired") =>
          if fields.contains("contentIndex") {
            return None
          } else {
            Retired
          }
        _ => return None
      }
      Some({ name, state, notice_index, })
    }
  }
}

///|
/// Project one system-prompt source into JSON. Absent flags stay absent;
/// `sections` is omitted on legacy whole-prompt messages.
/// Source: `message.ts` `SystemPromptMessageSource` and `admission.ts`
/// `replaceSystemPrompt`.
fn system_prompt_source_to_json(source : SystemPromptSource) -> Json {
  let fields : Map[String, Json] = Map([])
  fields["kind"] = Json::string("system-prompt")
  match source.sections {
    Some(sections) => {
      let encoded : Array[Json] = []
      for section in sections {
        encoded.push(system_prompt_section_to_json(section))
      }
      fields["sections"] = Json::array(encoded)
    }
    None => ()
  }
  if source.reset {
    fields["reset"] = Json::boolean(true)
  }
  if source.complete {
    fields["complete"] = Json::boolean(true)
  }
  Json::object(fields)
}

///|
/// Read one system-prompt source. The two flags are `true`-only upstream, so
/// any other representation is refused rather than coerced.
fn system_prompt_source_from_json(
  fields : Map[String, Json],
) -> SystemPromptSource? {
  let reset = match fields.get("reset") {
    None => false
    Some(value) =>
      match value {
        True => true
        _ => return None
      }
  }
  let complete = match fields.get("complete") {
    None => false
    Some(value) =>
      match value {
        True => true
        _ => return None
      }
  }
  match fields.get("sections") {
    None => Some({ complete, reset, sections: None, })
    Some(value) =>
      match as_array(value) {
        None => None
        Some(items) => {
          let decoded : Array[SystemPromptSectionState] = []
          for item in items {
            match system_prompt_section_from_json(item) {
              Some(section) => decoded.push(section)
              None => return None
            }
          }
          Some({ complete, reset, sections: Some(decoded), })
        }
      }
  }
}

///|
/// Project one message source into JSON. Source: the `MessageSourceMap` field
/// names at `packages/llm/llm/src/message.ts:104-138`.
pub fn message_source_to_json(source : MessageSource) -> Json {
  match source {
    User => Json::object({ "kind": Json::string("user") })
    Named(name, form) => {
      let fields : Map[String, Json] = Map([])
      // Upstream carries the producer's own kind on the wire; the shared
      // `plugin` tag was removed with `MessageSourceMap`.
      fields["kind"] = Json::string(name)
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
    SystemPrompt(source) => system_prompt_source_to_json(source)
  }
}

///|
/// Read one message source back out of JSON.
pub fn message_source_from_json(value : Json) -> MessageSource? {
  match as_object(value) {
    None => None
    Some(fields) =>
      match fields.get("kind").bind(as_string) {
        None => None
        Some(kind) =>
          match kind {
            "user" => Some(User)
            "system-prompt" =>
              system_prompt_source_from_json(fields).map(source => {
                SystemPrompt(source)
              })
            "model" =>
              match
                (
                  fields.get("provider").bind(as_string),
                  fields.get("model").bind(as_string),
                ) {
                (Some(provider), Some(model)) =>
                  Some(
                    Model(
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
              .map(call_id => Tool(tool_call_id(call_id)))
            // Every remaining kind is a producer-declared one: consumers fall
            // through unknown kinds, so the form fields decide whether it is a
            // snapshot, a notice, or opaque content.
            _ => context_form_from_json(fields).map(form => Named(kind, form))
          }
      }
  }
}

///|
/// Project one message into JSON: identity, role, content, and source.
/// Source: the `Message` shape at `packages/llm/llm/src/message.ts:140-150`.
pub fn message_to_json(message : Message) -> Json {
  let fields : Map[String, Json] = Map([])
  fields["id"] = Json::string(message.id.value)
  fields["role"] = Json::string(
    match message.role {
      System => "system"
      Developer => "developer"
      User => "user"
      Assistant => "assistant"
      Tool => "tool"
    },
  )
  fields["content"] = Json::array(content_blocks_to_json_list(message.content))
  fields["source"] = message_source_to_json(message.source)
  // `toolCallId`/`isError` are the tool-role message's own fields upstream;
  // `isError` is written only in the true case, as the TS wire shape does.
  match message.tool_call_id {
    Some(call_id) => fields["toolCallId"] = Json::string(call_id.value)
    None => ()
  }
  if message.is_error == Some(true) {
    fields["isError"] = Json::boolean(true)
  }
  Json::object(fields)
}

///|
/// Read one message back out of JSON. `None` when any field is missing or
/// unreadable, so a corrupt fold state is rejected rather than half-read.
pub fn message_from_json(value : Json) -> Message? {
  match as_object(value) {
    None => None
    Some(fields) => {
      let id = fields.get("id").bind(as_string)
      let role = match fields.get("role").bind(as_string) {
        Some("system") => Some(System)
        Some("developer") => Some(Developer)
        Some("user") => Some(User)
        Some("assistant") => Some(Assistant)
        Some("tool") => Some(Tool)
        _ => None
      }
      let content = match fields.get("content").map(as_array) {
        None | Some(None) => None
        Some(Some(blocks)) => content_blocks_from_json_list(blocks)
      }
      let source = fields.get("source").bind(message_source_from_json)
      // A tool-role message must answer exactly the call its source names;
      // either field missing is a corrupt fold state, not a partial message.
      let wire_tool_call_id = fields.get("toolCallId").bind(as_string)
      let is_error = optional_bool(fields, "isError")
      match (id, role, content, source) {
        (Some(id), Some(role), Some(content), Some(source)) =>
          match role {
            Tool =>
              match (wire_tool_call_id, source) {
                (Some(call_id), Tool(source_call_id)) =>
                  if call_id != source_call_id.value {
                    None
                  } else {
                    Some({
                      id: message_id(id),
                      role,
                      content,
                      source,
                      tool_call_id: Some(tool_call_id(call_id)),
                      is_error: Some(is_error.unwrap_or(false)),
                    })
                  }
                _ => None
              }
            _ =>
              Some({
                id: message_id(id),
                role,
                content,
                source,
                tool_call_id: None,
                is_error: None,
              })
          }
        _ => None
      }
    }
  }
}

///|
/// Project a message list into a JSON array.
pub fn messages_to_json(messages : Array[Message]) -> Array[Json] {
  let encoded : Array[Json] = []
  for message in messages {
    encoded.push(message_to_json(message))
  }
  encoded
}

///|
/// Read a JSON array back into a message list, or `None` when any element is
/// unreadable.
pub fn messages_from_json(values : Array[Json]) -> Array[Message]? {
  let messages : Array[Message] = []
  for value in values {
    match message_from_json(value) {
      Some(message) => messages.push(message)
      None => return None
    }
  }
  Some(messages)
}
