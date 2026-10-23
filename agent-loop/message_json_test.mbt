// Blackbox tests for the fold-state message codec.
//
// `message_json.mbt` has no TS counterpart to cite: TS's `Message` IS the JSON
// the inbox projection stores, so the codec exists only in the port. The cases
// below pin the round trip the module owns — every field of every variant the
// port can represent, written and read back — and the two places where the
// module header's lossless claim does not hold (see the snapshot and notice
// cases below).

///|
/// The message one encoded value decodes to, or an abort naming the expectation.
fn read_back(value : Json) -> @llm.Message {
  match @agent_loop.message_from_json(value) {
    Some(message) => message
    None => abort("expected the encoded message to decode")
  }
}

///|
/// One encode-then-decode cycle through the fold-state codec.
fn round_trip(message : @llm.Message) -> @llm.Message {
  read_back(@agent_loop.message_to_json(message))
}

///|
/// One plugin-owned user message carrying a declared context form.
fn plugin_form_message(
  plugin : String,
  form : @llm.ContextForm,
) -> @llm.Message {
  @llm.create_user_message(
    id=@llm.message_id("plugin-message"),
    content=[@llm.Text({ text: "context", })],
    source=@llm.Named(plugin, form),
  )
}

///|
/// One assistant message carrying the caller's blocks, from a model source.
fn model_message(content : Array[@llm.ContentBlock]) -> @llm.Message {
  assistant_message("openai", "gpt-5", content)
}

///|
/// One image attachment reference under the caller's media type and name.
fn image_attachment(
  media_type : @llm.ImageMediaType,
  name : String?,
) -> @llm.ImageAttachmentRef {
  {
    attachment_id: "attachment-1",
    media_type,
    bytes: 2048,
    width: 640,
    height: 480,
    name,
    original_dimensions: None,
  }
}

///|
/// One image block over one attachment, with the caller's offload decision.
fn image_block(
  media_type : @llm.ImageMediaType,
  name : String?,
  offloaded : Bool,
) -> @llm.ContentBlock {
  @llm.Image({ attachment: image_attachment(media_type, name), offloaded, })
}

///|
/// One tool-call block under the caller's correlation id.
fn tool_call(id : String, arguments : String) -> @llm.ContentBlock {
  @llm.ToolCall({ id: @llm.tool_call_id(id), name: "search", arguments, })
}

///|
/// The `Object` payload of one encoded value, for reading field shapes.
fn fields_of(value : Json) -> Map[String, Json] {
  match value {
    Object(fields) => fields
    _ => abort("expected a JSON object")
  }
}

///|
/// Source: `message_to_json` / `message_from_json`. The plain case the fold
/// state always carries: one user message and its text.
test "round-trips a plain user text message (message_json.mbt)" {
  let original = user_message("hello there")
  let decoded = round_trip(original)
  assert_eq(decoded, original)
  assert_eq(decoded.id, original.id)
  assert_eq(decoded.role, original.role)
  assert_eq(decoded.source, @llm.User)
  assert_eq(first_text(decoded), Some("hello there"))
}

///|
/// Source: the `Undeclared` arm — no `form` field is written, and its absence
/// reads back as the undeclared default rather than as a rejection.
test "round-trips a plugin message with an undeclared form (message_json.mbt)" {
  let original = plugin_message("dsh-context", "workspace rules")
  let decoded = round_trip(original)
  assert_eq(decoded, original)
  assert_eq(decoded.source, @llm.Named("dsh-context", @llm.Undeclared))
}

///|
/// Source: the `Instructions` arm of the context-form codec.
test "round-trips a plugin message with an instructions form (message_json.mbt)" {
  let original = plugin_form_message("dsh-instructions", @llm.Instructions)
  let decoded = round_trip(original)
  assert_eq(decoded, original)
  assert_eq(decoded.source, @llm.Named("dsh-instructions", @llm.Instructions))
}

///|
/// Source: the `Catalog` arm of the context-form codec.
test "round-trips a plugin message with a catalog form (message_json.mbt)" {
  let original = plugin_form_message("dsh-catalog", @llm.Catalog)
  let decoded = round_trip(original)
  assert_eq(decoded, original)
  assert_eq(decoded.source, @llm.Named("dsh-catalog", @llm.Catalog))
}

///|
/// Source: the `Relay` arm of the context-form codec.
test "round-trips a plugin message with a relay form (message_json.mbt)" {
  let original = plugin_form_message("dsh-relay", @llm.Relay)
  let decoded = round_trip(original)
  assert_eq(decoded, original)
  assert_eq(decoded.source, @llm.Named("dsh-relay", @llm.Relay))
}

///|
/// Source: the `Recall` arm of the context-form codec.
test "round-trips a plugin message with a recall form (message_json.mbt)" {
  let original = plugin_form_message("dsh-recall", @llm.Recall)
  let decoded = round_trip(original)
  assert_eq(decoded, original)
  assert_eq(decoded.source, @llm.Named("dsh-recall", @llm.Recall))
}

///|
/// Source: the `Snapshot` arm of the context-form codec.
///
/// A snapshot's sections ride BESIDE its `form` tag, which is the shape TS's
/// `ContextFormed` declares (`message.ts:96-100`) and the shape the
/// runtime-context projection produces (`@llm.Named(SOURCE, @llm.Snapshot(...))`).
/// The round trip is therefore exact, including the section order.
test "round-trips a snapshot-form plugin message (message_json.mbt)" {
  let sections : Array[@llm.ContextSnapshotSection] = [
    { name: "workspace", text: "src/", },
    { name: "tools", text: "search", },
  ]
  let original = plugin_form_message("dsh-context", @llm.Snapshot(sections))
  let decoded = round_trip(original)
  assert_eq(decoded, original)
  assert_eq(decoded.source, @llm.Named("dsh-context", @llm.Snapshot(sections)))
}

///|
/// Source: the `Notice` arm of the context-form codec.
///
/// The summary is the whole payload of a notice — `model-selection.ts:123`
/// builds one out of `boundContextSummary` — so it rides the wire beside the
/// tag and reads back verbatim.
test "round-trips a notice-form plugin message with its summary (message_json.mbt)" {
  let original = plugin_form_message(
    "dsh-compaction",
    @llm.Notice("compaction ran"),
  )
  let decoded = round_trip(original)
  assert_eq(decoded, original)
  assert_eq(
    decoded.source,
    @llm.Named("dsh-compaction", @llm.Notice("compaction ran")),
  )
}

///|
/// Source: the `Model` arm without a replay state — the field is simply absent
/// and reads back as `None`.
test "round-trips a model message without a replay state (message_json.mbt)" {
  let original = model_message([@llm.Text({ text: "answer", })])
  let decoded = round_trip(original)
  assert_eq(decoded, original)
  assert_eq(decoded.role, @llm.Assistant)
  assert_eq(decoded.source, @llm.Model("openai", "gpt-5", None))
}

///|
/// Source: the `Model` arm carrying a replay state, the only place a `Model`
/// source records the adapter state it replays.
test "round-trips a model message with a replay state (message_json.mbt)" {
  let original = @llm.create_assistant_message(
    id=@llm.message_id("model-message"),
    content=[@llm.Text({ text: "answer", })],
    provider="openai",
    model="gpt-5",
    replay_state=Some("{\"response\":{\"id\":\"r1\"}}"),
  )
  let decoded = round_trip(original)
  assert_eq(decoded, original)
  assert_eq(
    decoded.source,
    @llm.Model("openai", "gpt-5", Some("{\"response\":{\"id\":\"r1\"}}")),
  )
}

///|
/// Source: the `Tool` message source over a tool-result block, in the failure
/// case — `isError` is written, and read back as true.
test "round-trips a failing tool-result message (message_json.mbt)" {
  let original = @llm.create_tool_result_message(
    id=@llm.message_id("tool-message"),
    input={
      call_id: @llm.tool_call_id("call-1"),
      content: [@llm.Text({ text: "denied", })],
      is_error: true,
    },
  )
  let decoded = round_trip(original)
  assert_eq(decoded, original)
  assert_eq(decoded.id, original.id)
  assert_eq(decoded.role, original.role)
  assert_eq(decoded.source, @llm.Tool(@llm.tool_call_id("call-1")))
  assert_eq(decoded.role, @llm.Tool)
  assert_eq(decoded.tool_call_id, Some(@llm.tool_call_id("call-1")))
  assert_eq(decoded.is_error, Some(true))
}

///|
/// Source: the same message in the success case, where `isError` is written
/// only in the true case and its absence means false.
test "round-trips a successful tool-result message (message_json.mbt)" {
  let original = @llm.create_tool_result_message(
    id=@llm.message_id("tool-message"),
    input={
      call_id: @llm.tool_call_id("call-2"),
      content: [@llm.Text({ text: "3 results", })],
      is_error: false,
    },
  )
  let decoded = round_trip(original)
  assert_eq(decoded, original)
  assert_eq(decoded.role, original.role)
  assert_eq(decoded.role, @llm.Tool)
  assert_eq(decoded.tool_call_id, Some(@llm.tool_call_id("call-2")))
  assert_eq(decoded.is_error, Some(false))
}

///|
/// Source: the `text` arm of the block codec.
test "round-trips a text block (message_json.mbt)" {
  let original = model_message([@llm.Text({ text: "visible", })])
  let decoded = round_trip(original)
  assert_eq(decoded.content, original.content)
  assert_eq(decoded.content, [@llm.Text({ text: "visible", })])
}

///|
/// Source: the `reasoning` arm of the block codec, which shares the `text`
/// field name with visible text but not its type tag.
test "round-trips a reasoning block (message_json.mbt)" {
  let original = model_message([@llm.Reasoning({ text: "thinking", })])
  let decoded = round_trip(original)
  assert_eq(decoded.content, original.content)
  assert_eq(decoded.content, [@llm.Reasoning({ text: "thinking", })])
}

///|
/// Source: the `image` arm, over both values of `offloaded` and both name
/// shapes, including the image block's own `offloaded` field — an image without
/// the offload decision must not read back as one that has it.
test "round-trips an image block with and without a name and an offload flag (message_json.mbt)" {
  let names : Array[String?] = [None, Some("screenshot.png")]
  for offloaded in [false, true] {
    for name in names {
      let block = image_block(@llm.Png, name, offloaded)
      let original = model_message([block])
      let decoded = round_trip(original)
      assert_eq(decoded, original)
      assert_eq(decoded.content, [block])
    }
  }
  let flagged = fields_of(
    @agent_loop.content_block_to_json(image_block(@llm.Png, None, true)),
  )
  assert_eq(flagged.get("offloaded"), Some(Json::boolean(true)))
  let plain = fields_of(
    @agent_loop.content_block_to_json(image_block(@llm.Png, None, false)),
  )
  assert_eq(plain.get("offloaded"), None)
}

///|
/// Source: the `file` arm of the block codec, whose reference shares no field
/// with the image reference beyond `attachment_id`.
test "round-trips a file block (message_json.mbt)" {
  let block : @llm.ContentBlock = @llm.File({
    attachment: { attachment_id: "file-1", name: "notes.txt", bytes: 42, },
  })
  let original = model_message([block])
  let decoded = round_trip(original)
  assert_eq(decoded, original)
  assert_eq(decoded.content, [block])
}

///|
/// Source: the `tool-call` arm, including the raw JSON `arguments` string the
/// model produced, which is carried verbatim.
test "round-trips a tool-call block (message_json.mbt)" {
  let block = tool_call("call-1", "{\"q\":\"moonbit\"}")
  let original = model_message([block])
  let decoded = round_trip(original)
  assert_eq(decoded, original)
  assert_eq(decoded.content, [block])
}

///|
/// Source: a tool-role message whose content is a block LIST — the v4 shape,
/// where the result is the message's own content rather than a wrapper block.
test "round-trips a tool-role message with several content blocks (message_json.mbt)" {
  let blocks : Array[@llm.ContentBlock] = [
    @llm.Text({ text: "step one", }),
    @llm.Reasoning({ text: "step two", }),
  ]
  let original = @llm.create_tool_result_message(
    id=@llm.message_id("tool-message"),
    input={
      call_id: @llm.tool_call_id("call-1"),
      content: blocks,
      is_error: false,
    },
  )
  let decoded = round_trip(original)
  assert_eq(decoded, original)
  assert_eq(decoded.content, blocks)
}

///|
/// Source: the whole `ContentBlock` vocabulary in one message, in stream order,
/// with the message identity preserved across the cycle.
test "round-trips a message carrying every block kind (message_json.mbt)" {
  let content : Array[@llm.ContentBlock] = [
    @llm.Text({ text: "visible", }),
    @llm.Reasoning({ text: "thinking", }),
    image_block(@llm.Jpeg, Some("shot.jpg"), true),
    @llm.File({
      attachment: { attachment_id: "file-1", name: "notes.txt", bytes: 42, },
    }),
    tool_call("call-1", "{}"),
    @llm.ToolAddition("read_file"),
    @llm.ToolRemoval("grep"),
  ]
  let original = model_message(content)
  let decoded = round_trip(original)
  assert_eq(decoded, original)
  assert_eq(decoded.content.length(), 7)
  assert_eq(decoded.id, original.id)
}

///|
/// Source: `messages_to_json` / `messages_from_json` — a whole pending list
/// survives in order, and an empty list decodes to an empty list rather than to
/// a rejection.
test "round-trips a message list through the list codec (message_json.mbt)" {
  let messages : Array[@llm.Message] = [
    user_message("one"),
    model_message([@llm.Text({ text: "two", })]),
    plugin_message("dsh-context", "three"),
  ]
  let encoded = @agent_loop.messages_to_json(messages)
  assert_eq(encoded.length(), 3)
  assert_eq(@agent_loop.messages_from_json(encoded), Some(messages))
  match @agent_loop.messages_from_json(encoded) {
    Some(decoded) => assert_eq(roles(decoded), ["user", "assistant", "user"])
    None => abort("expected the message list to decode")
  }
  let empty : Array[@llm.Message] = []
  assert_eq(@agent_loop.messages_from_json([]), Some(empty))
}

///|
/// Source: the `as_object` guard every entry point opens with — a value that is
/// not an object is rejected rather than read field by field.
test "rejects a value that is not a JSON object (message_json.mbt)" {
  assert_true(
    @agent_loop.message_from_json(Json::string("not a message")) is None,
  )
  assert_true(@agent_loop.message_from_json(Json::null()) is None)
  assert_true(@agent_loop.message_from_json(Json::array([])) is None)
  assert_true(@agent_loop.content_block_from_json(Json::number(1.5)) is None)
  assert_true(@agent_loop.image_attachment_from_json(Json::null()) is None)
  assert_true(@agent_loop.file_attachment_from_json(Json::string("x")) is None)
}

///|
/// Source: the four-field admission in `message_from_json` — each of the four
/// required fields is load-bearing, so dropping any one of them rejects the
/// whole message instead of half-reading it.
test "rejects a message missing one required field (message_json.mbt)" {
  let complete : Map[String, Json] = Map([])
  complete["id"] = Json::string("m-1")
  complete["role"] = Json::string("user")
  complete["content"] = Json::array([
    @agent_loop.content_block_to_json(@llm.Text({ text: "hi", })),
  ])
  complete["source"] = @agent_loop.message_source_to_json(@llm.User)
  assert_true(@agent_loop.message_from_json(Json::object(complete)) is Some(_))
  for missing in ["id", "role", "content", "source"] {
    let partial : Map[String, Json] = Map([])
    for key, value in complete {
      if key != missing {
        partial[key] = value
      }
    }
    assert_true(@agent_loop.message_from_json(Json::object(partial)) is None)
  }
  // An unrecognized role is rejected the same way a missing one is.
  complete["role"] = Json::string("tool")
  assert_true(@agent_loop.message_from_json(Json::object(complete)) is None)
}

///|
/// Source: the block-tag dispatch in `content_block_from_json` — an unknown
/// `type` has no reader, and because a partially decoded content list is never
/// a valid message, one unknown block rejects the whole list.
test "rejects an unknown content block type (message_json.mbt)" {
  let unknown = Json::object({
    "type": Json::string("video"),
    "text": Json::string("x"),
  })
  assert_true(@agent_loop.content_block_from_json(unknown) is None)
  assert_true(@agent_loop.content_blocks_from_json_list([unknown]) is None)
  assert_true(
    @agent_loop.content_blocks_from_json_list([
      @agent_loop.content_block_to_json(@llm.Text({ text: "readable", })),
      unknown,
    ])
    is None,
  )
}

///|
/// Source: `image_attachment_to_json` / `image_attachment_from_json`, over each
/// `@llm.ImageMediaType` and both name shapes.
test "round-trips an image attachment for every media type (message_json.mbt)" {
  for media_type in [@llm.Png, @llm.Jpeg, @llm.Webp, @llm.Gif] {
    for name in ([None, Some("shot")] : Array[String?]) {
      let attachment = image_attachment(media_type, name)
      assert_eq(
        @agent_loop.image_attachment_from_json(
          @agent_loop.image_attachment_to_json(attachment),
        ),
        Some(attachment),
      )
    }
  }
  assert_eq(
    @agent_loop.image_attachment_from_json(
      @agent_loop.image_attachment_to_json(image_attachment(@llm.Png, None)),
    ).map(attachment => @llm.image_media_type_name(attachment.media_type)),
    Some("image/png"),
  )
}

///|
/// Source: `file_attachment_to_json` / `file_attachment_from_json` — the
/// three-field reference, whose `bytes` is the digest length and not the
/// image's dimensions.
test "round-trips a file attachment (message_json.mbt)" {
  let attachment : @llm.FileAttachmentRef = {
    attachment_id: "file-1",
    name: "notes.txt",
    bytes: 42,
  }
  assert_eq(
    @agent_loop.file_attachment_from_json(
      @agent_loop.file_attachment_to_json(attachment),
    ),
    Some(attachment),
  )
  assert_true(
    @agent_loop.file_attachment_from_json(
      Json::object({
        "attachment_id": Json::string("file-1"),
        "name": Json::string("notes.txt"),
      }),
    )
    is None,
  )
}
