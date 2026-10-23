// Black-box tests for the message JSON codec at its new home.
//
// The codec moved here from `agent-loop/message_json.mbt`; these cases pin the
// durable wire spelling (camelCase attachment members) and the full
// message/source/block vocabulary. `agent-loop/message_json_test.mbt` still
// covers the same behaviour through the compatibility wrappers.

///|
/// One image attachment reference with every member.
fn codec_image() -> @llm.ImageAttachmentRef {
  {
    attachment_id: "image-1",
    media_type: @llm.Png,
    bytes: 10,
    width: 2,
    height: 3,
    name: Some("a.png"),
    original_dimensions: Some({ width: 4, height: 6, }),
  }
}

///|
test "image attachments use the durable wire spelling" {
  let encoded = @llm.image_attachment_to_json(codec_image())
  assert_eq(
    encoded.stringify(),
    "{\"attachmentId\":\"image-1\",\"mediaType\":\"image/png\",\"bytes\":10,\"width\":2,\"height\":3,\"name\":\"a.png\",\"originalDimensions\":{\"width\":4,\"height\":6}}",
  )
  assert_eq(@llm.image_attachment_from_json(encoded), Some(codec_image()))
}

///|
test "file attachments use the durable wire spelling" {
  let attachment : @llm.FileAttachmentRef = {
    attachment_id: "file-1",
    name: "notes.txt",
    bytes: 42,
  }
  let encoded = @llm.file_attachment_to_json(attachment)
  assert_eq(
    encoded.stringify(),
    "{\"attachmentId\":\"file-1\",\"name\":\"notes.txt\",\"bytes\":42}",
  )
  assert_eq(@llm.file_attachment_from_json(encoded), Some(attachment))
}

///|
test "every content block variant round trips" {
  let blocks : Array[@llm.ContentBlock] = [
    @llm.Text({ text: "hello", }),
    @llm.Reasoning({ text: "thinking", }),
    @llm.Image({ attachment: codec_image(), offloaded: true, }),
    @llm.Image({ attachment: codec_image(), offloaded: false, }),
    @llm.File({
      attachment: { attachment_id: "file-1", name: "n.txt", bytes: 1, },
    }),
    @llm.ToolCall({
      id: @llm.tool_call_id("call-1"),
      name: "read",
      arguments: "{\"a\":1}",
    }),
    @llm.ToolAddition("bash"),
    @llm.ToolRemoval("bash"),
  ]
  for block in blocks {
    assert_eq(
      @llm.content_block_from_json(@llm.content_block_to_json(block)),
      Some(block),
    )
  }
  assert_eq(
    @llm.content_blocks_from_json_list(@llm.content_blocks_to_json_list(blocks)),
    Some(blocks),
  )
}

///|
test "every message source variant round trips" {
  let sources : Array[@llm.MessageSource] = [
    @llm.User,
    @llm.SystemPrompt,
    @llm.Model("mock", "mock", Some("{\"id\":1}")),
    @llm.Model("mock", "mock", None),
    @llm.Tool(@llm.tool_call_id("call-1")),
    @llm.Named("runtime-context", @llm.Undeclared),
    @llm.Named("runtime-context", @llm.Instructions),
    @llm.Named("runtime-context", @llm.Catalog),
    @llm.Named(
      "runtime-context",
      @llm.Snapshot([{ name: "section", text: "body", }]),
    ),
    @llm.Named("runtime-context", @llm.Notice("summary")),
    @llm.Named("runtime-context", @llm.Relay),
    @llm.Named("runtime-context", @llm.Recall),
  ]
  for source in sources {
    assert_eq(
      @llm.message_source_from_json(@llm.message_source_to_json(source)),
      Some(source),
    )
  }
}

///|
test "messages round trip every role, including the tool-role identity" {
  let tool_source = @llm.MessageSource::Tool(@llm.tool_call_id("call-1"))
  let tool : @llm.Message = {
    id: @llm.message_id("result"),
    role: Tool,
    content: [@llm.Text({ text: "done", })],
    source: tool_source,
    tool_call_id: Some(@llm.tool_call_id("call-1")),
    is_error: Some(true),
  }
  let ordinary : Array[@llm.Message] = [
    {
      id: @llm.message_id("system"),
      role: System,
      content: [@llm.Text({ text: "prompt", })],
      source: @llm.SystemPrompt,
      tool_call_id: None,
      is_error: None,
    },
    {
      id: @llm.message_id("developer"),
      role: Developer,
      content: [@llm.ToolAddition("bash")],
      source: @llm.Named("runtime-context", @llm.Undeclared),
      tool_call_id: None,
      is_error: None,
    },
    {
      id: @llm.message_id("input"),
      role: User,
      content: [@llm.Text({ text: "hello", })],
      source: @llm.User,
      tool_call_id: None,
      is_error: None,
    },
    {
      id: @llm.message_id("assistant"),
      role: Assistant,
      content: [@llm.Text({ text: "hello", })],
      source: @llm.Model("mock", "mock", None),
      tool_call_id: None,
      is_error: None,
    },
  ]
  for message in ordinary {
    assert_eq(
      @llm.message_from_json(@llm.message_to_json(message)),
      Some(message),
    )
  }
  assert_eq(@llm.message_from_json(@llm.message_to_json(tool)), Some(tool))
  assert_eq(
    @llm.messages_from_json(@llm.messages_to_json(ordinary)),
    Some(ordinary),
  )
}

///|
test "a tool message whose identity disagrees with its source is refused" {
  let row = Json::object({
    "id": Json::string("result"),
    "role": Json::string("tool"),
    "source": Json::object({
      "kind": Json::string("tool"),
      "callId": Json::string("call-1"),
    }),
    "toolCallId": Json::string("call-2"),
    "content": Json::array([]),
  })
  assert_eq(@llm.message_from_json(row), None)
}

///|
test "partial messages and unknown blocks are refused" {
  assert_eq(@llm.message_from_json(Json::object({})), None)
  assert_eq(
    @llm.message_from_json(
      Json::object({
        "id": Json::string("input"),
        "role": Json::string("user"),
        "source": Json::object({ "kind": Json::string("user") }),
        "content": Json::array([
          Json::object({ "type": Json::string("unknown-block") }),
        ]),
      }),
    ),
    None,
  )
}
