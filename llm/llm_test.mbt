// Blackbox tests for the llm message vocabulary.
// Behavior cases mirror the TS originals:
// - `packages/llm/llm/tests/content.spec.ts`
// - `packages/llm/llm/tests/message.spec.ts`

///|
fn image_ref(bytes : Int) -> @llm.ImageAttachmentRef {
  {
    attachment_id: "sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
    media_type: @llm.Png,
    bytes,
    width: 1,
    height: 1,
    name: None,
  }
}

///|
fn image_block(bytes : Int, offloaded? : Bool = false) -> @llm.ContentBlock {
  @llm.Image({ attachment: image_ref(bytes), offloaded, })
}

///|
fn plugin_source() -> @llm.MessageSource {
  @llm.Plugin("test", @llm.Undeclared)
}

///|
fn user_message(content : Array[@llm.ContentBlock]) -> @llm.Message {
  @llm.create_user_message(
    id=@llm.message_id("m"),
    content~,
    source=plugin_source(),
  )
}

///|
fn file_ref() -> @llm.FileAttachmentRef {
  { attachment_id: "sha256:bbbbbbbbbbbb", name: "notes.txt", bytes: 3, }
}

///|
test "required_image_offload visits image occurrences at every tool-result depth in message order" {
  let seen : Array[Int] = []
  let content : Array[@llm.ContentBlock] = [
    @llm.Text({ text: "before", }),
    image_block(1),
    @llm.ToolResult({
      tool_call_id: @llm.tool_call_id("shot"),
      content: [
        @llm.Text({ text: "x", }),
        image_block(2),
        @llm.ToolResult({
          tool_call_id: @llm.tool_call_id("nested"),
          content: [
            @llm.ToolResult({
              tool_call_id: @llm.tool_call_id("deep"),
              content: [image_block(4)],
              is_error: false,
            }),
          ],
          is_error: false,
        }),
      ],
      is_error: false,
    }),
    image_block(3),
  ]
  let count = @llm.required_image_offload(
    [user_message(content)],
    {
      representation: @llm.Raw,
      max_bytes: None,
      max_images: Some(0),
      byte_quantum: None,
      count_quantum: None,
    },
    block => {
      seen.push(block.attachment.bytes)
      block.attachment.bytes
    },
  )
  assert_eq(count, 4)
  assert_eq(seen, [1, 2, 4, 3])
}

///|
test "project_offloaded_images keeps messages without offloaded occurrences" {
  let messages = [user_message([image_block(300)])]
  let projected = @llm.project_offloaded_images(messages, _ => "[omitted]")
  assert_eq(projected, messages)
}

///|
test "project_offloaded_images replaces marked top-level and nested occurrences" {
  let messages = [
    user_message([
      @llm.ToolResult({
        tool_call_id: @llm.tool_call_id("shot"),
        content: [image_block(3, offloaded=true)],
        is_error: false,
      }),
    ]),
    user_message([image_block(3, offloaded=true), image_block(3)]),
  ]
  let projected = @llm.project_offloaded_images(messages, attachment => {
    "[omitted]:\{attachment.bytes}"
  })
  assert_eq(projected[0].content, [
    @llm.ToolResult({
      tool_call_id: @llm.tool_call_id("shot"),
      content: [@llm.Text({ text: "[omitted]:3", })],
      is_error: false,
    }),
  ])
  assert_eq(projected[1].content, [
    @llm.Text({ text: "[omitted]:3", }),
    image_block(3),
  ])
  // The durable input is not mutated.
  assert_eq(messages[1].content[0], image_block(3, offloaded=true))
}

///|
test "project_offloaded_images keeps unchanged nested content while replacing a later occurrence" {
  let nested = @llm.ToolResult({
    tool_call_id: @llm.tool_call_id("text-only"),
    content: [@llm.Text({ text: "kept", })],
    is_error: false,
  })
  let messages = [user_message([nested, image_block(3, offloaded=true)])]
  assert_eq(
    @llm.project_offloaded_images(messages, _ => "[omitted]")[0].content,
    [nested, @llm.Text({ text: "[omitted]", })],
  )
}

///|
fn offload_request(
  lengths : Array[Int],
  offloaded : Array[Int],
) -> Array[@llm.Message] {
  let content : Array[@llm.ContentBlock] = []
  for index, bytes in lengths {
    content.push(image_block(bytes, offloaded=offloaded.contains(index)))
  }
  [user_message(content)]
}

///|
fn bytes_of(block : @llm.ImageBlock) -> Int {
  block.attachment.bytes
}

///|
fn raw_budget() -> @llm.LlmImageRequestBudget {
  {
    representation: @llm.Raw,
    max_bytes: None,
    max_images: None,
    byte_quantum: None,
    count_quantum: None,
  }
}

///|
test "required_image_offload removes nothing under unbounded budgets and whole quanta past them" {
  let lengths = [4, 4, 4, 4]
  assert_eq(
    @llm.required_image_offload(
      offload_request(lengths, []),
      raw_budget(),
      bytes_of,
    ),
    0,
  )
  assert_eq(
    @llm.required_image_offload(
      offload_request(lengths, []),
      { ..raw_budget(), max_bytes: Some(16), },
      bytes_of,
    ),
    0,
  )
  assert_eq(
    @llm.required_image_offload(
      offload_request(lengths, []),
      { ..raw_budget(), max_images: Some(4), },
      bytes_of,
    ),
    0,
  )
  // One excess image rounds up to the whole count quantum.
  let five = [4, 4, 4, 4]
  five.push(4)
  assert_eq(
    @llm.required_image_offload(
      offload_request(five, []),
      { ..raw_budget(), max_images: Some(4), count_quantum: Some(2), },
      bytes_of,
    ),
    2,
  )
  // One excess byte removes a whole byte quantum, crossing the second image.
  let five_one = [4, 4, 4, 4]
  five_one.push(1)
  assert_eq(
    @llm.required_image_offload(
      offload_request(five_one, []),
      { ..raw_budget(), max_bytes: Some(16), byte_quantum: Some(5), },
      bytes_of,
    ),
    2,
  )
  // 129 one-mebibyte images under a 128 MiB bound with a 64 MiB quantum
  // offload the oldest 65.
  let mib = 1024 * 1024
  let many : Array[Int] = []
  for _ in 0..<129 {
    many.push(mib)
  }
  assert_eq(
    @llm.required_image_offload(
      offload_request(many, []),
      {
        ..raw_budget(),
        max_bytes: Some(128 * mib),
        byte_quantum: Some(64 * mib),
      },
      bytes_of,
    ),
    65,
  )
}

///|
test "required_image_offload skips offloaded occurrences and accounts inline bytes by their base64 length" {
  let base64_budget = {
    ..raw_budget(),
    representation: @llm.Base64,
    max_bytes: Some(8),
  }
  assert_eq(
    @llm.required_image_offload(
      offload_request([3, 3, 3], []),
      base64_budget,
      bytes_of,
    ),
    1,
  )
  assert_eq(
    @llm.required_image_offload(
      offload_request([3, 3, 3], [0]),
      base64_budget,
      bytes_of,
    ),
    0,
  )
}

///|
test "text_only_image_text is deterministic per attachment id" {
  assert_eq(
    @llm.text_only_image_text(image_ref(42)),
    "[image omitted because this model accepts text only; attachment sha256:aaaaaaaa]",
  )
}

///|
test "project_images_for_text_model replaces direct and nested images and keeps the rest" {
  let nested = @llm.ToolResult({
    tool_call_id: @llm.tool_call_id("shot"),
    content: [image_block(2)],
    is_error: false,
  })
  let messages = [
    user_message([@llm.Text({ text: "kept", }), image_block(1)]),
    user_message([nested]),
  ]
  let projected = @llm.project_images_for_text_model(messages)
  let omitted = "[image omitted because this model accepts text only; attachment sha256:aaaaaaaa]"
  assert_eq(projected[0].content, [
    @llm.Text({ text: "kept", }),
    @llm.Text({ text: omitted, }),
  ])
  assert_eq(projected[1].content, [
    @llm.ToolResult({
      tool_call_id: @llm.tool_call_id("shot"),
      content: [@llm.Text({ text: omitted, })],
      is_error: false,
    }),
  ])
  // Image-free history is returned unchanged.
  let image_free = [user_message([@llm.Text({ text: "only text", })])]
  assert_eq(@llm.project_images_for_text_model(image_free), image_free)
}

///|
test "content_has_file detects file blocks at the top level and inside nested tool results" {
  let top_level = [@llm.File({ attachment: file_ref(), })]
  assert_true(@llm.content_has_file(top_level))
  let nested = [
    @llm.ToolResult({
      tool_call_id: @llm.tool_call_id("t"),
      content: [
        @llm.Text({ text: "x", }),
        @llm.File({ attachment: file_ref(), }),
      ],
      is_error: false,
    }),
  ]
  assert_true(@llm.content_has_file(nested))
  assert_false(@llm.content_has_file([@llm.Text({ text: "plain", })]))
}

///|
test "file_handle_text renders the handle with the read path or the explicit no-path fallback" {
  assert_eq(
    @llm.file_handle_text(file_ref(), readonly_path=None),
    "[File \"notes.txt\" (3 bytes, sha256:bbbbbbbb) was uploaded, but the current execution environment cannot access a readable path. Report that limitation if its contents are needed; do not claim to have read it.]",
  )
  assert_eq(
    @llm.file_handle_text(file_ref(), readonly_path=Some("/tmp/notes.txt")),
    "[File \"notes.txt\" (3 bytes, sha256:bbbbbbbb): verbatim read-only copy saved at \"/tmp/notes.txt\". Read that path with your file tools when its contents are needed; copy it to a writable location before modifying it. When delegating file work, include this saved path in the delegation prompt; only subagents sharing this execution environment can read it.]",
  )
}

///|
test "project_files_to_text replaces every file occurrence and keeps file-free history identical" {
  let messages = [
    user_message([@llm.File({ attachment: file_ref(), })]),
    user_message([@llm.Text({ text: "no files", })]),
  ]
  let resolve : (@llm.FileAttachmentRef) -> String? = _ => {
    Some("/store/notes.txt")
  }
  let projected = @llm.project_files_to_text(messages, resolve)
  assert_eq(projected[0].content, [
    @llm.Text({
      text: "[File \"notes.txt\" (3 bytes, sha256:bbbbbbbb): verbatim read-only copy saved at \"/store/notes.txt\". Read that path with your file tools when its contents are needed; copy it to a writable location before modifying it. When delegating file work, include this saved path in the delegation prompt; only subagents sharing this execution environment can read it.]",
    }),
  ])
  assert_eq(projected[1].content, messages[1].content)
}

///|
test "request_image_handle_text describes the request preview and the normalized access path" {
  assert_eq(
    @llm.request_image_handle_text(
      image_ref(7),
      version_width=512,
      version_height=256,
    ),
    "Image sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa; request preview 512x256px. It may be resized or re-encoded; source dimensions, format, and byte size may differ.",
  )
  assert_eq(
    @llm.request_image_handle_text(
      image_ref(7),
      version_width=512,
      version_height=256,
      access=Some({ readonly_path: "/store/normalized.png", }),
    ),
    "Image sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa; request preview 512x256px. Normalized copy (read-only; may be resized or re-encoded): \"/store/normalized.png\" (1x1px, image/png). Source dimensions, format, and byte size may differ. Copy to a writable path ending in .png before editing.",
  )
}

///|
test "offloaded_image_text names the identity with and without a local path" {
  let id = "sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
  assert_eq(
    @llm.offloaded_image_text(image_ref(3)),
    "[image omitted to fit request image limits; \{id}. No local normalized image path is available; ask the user to attach it again if needed.]",
  )
  assert_eq(
    @llm.offloaded_image_text(
      image_ref(3),
      access=Some({ readonly_path: "/store/n.png", }),
    ),
    "[image omitted to fit request image limits; \{id}. Normalized copy (read-only; may be resized or re-encoded): \"/store/n.png\" (1x1px, image/png). Source dimensions, format, and byte size may differ. Copy to a writable path ending in .png before editing.]",
  )
}

///|
test "bound_context_summary keeps short accounts and ellipsizes long ones" {
  assert_eq(@llm.bound_context_summary("short"), "short")
  let buf = StringBuilder()
  for _ in 0..<200 {
    buf.write_char('a')
  }
  let bounded = @llm.bound_context_summary(buf.to_string())
  assert_eq(bounded.length(), 120)
  let last : UInt16 = bounded[119]
  assert_eq(last, 0x2026)
}

///|
test "create_system_message records empty prompt as no content blocks" {
  let empty = @llm.create_system_message(
    id=@llm.message_id("s1"),
    text="",
    plugin="test",
  )
  assert_eq(empty.role, @llm.System)
  assert_eq(empty.content, [])
  let rendered = @llm.create_system_message(
    id=@llm.message_id("s2"),
    text="You are helpful.",
    plugin="test",
  )
  assert_eq(rendered.content, [@llm.Text({ text: "You are helpful.", })])
  assert_eq(rendered.source, @llm.Plugin("test", @llm.Undeclared))
}

///|
test "create_tool_result_message carries call correlation in content and source" {
  let message = @llm.create_tool_result_message(id=@llm.message_id("r1"), input={
    call_id: @llm.tool_call_id("call-1"),
    content: [@llm.Text({ text: "result", })],
    is_error: true,
  })
  assert_eq(message.role, @llm.User)
  assert_eq(message.source, @llm.Tool(@llm.tool_call_id("call-1")))
  assert_eq(message.content, [
    @llm.ToolResult({
      tool_call_id: @llm.tool_call_id("call-1"),
      content: [@llm.Text({ text: "result", })],
      is_error: true,
    }),
  ])
}

///|
test "create_message copies the content array so caller mutation cannot leak in" {
  let content : Array[@llm.ContentBlock] = [@llm.Text({ text: "before", })]
  let message = @llm.create_message(
    id=@llm.message_id("m1"),
    role=@llm.User,
    content~,
    source=plugin_source(),
  )
  content[0] = @llm.Text({ text: "after", })
  assert_eq(message.content, [@llm.Text({ text: "before", })])
}

///|
test "create_assistant_message stores provider route and replay state on the model source" {
  let message = @llm.create_assistant_message(
    id=@llm.message_id("a1"),
    content=[@llm.Text({ text: "hello", })],
    provider="deepseek",
    model="deepseek-chat",
    replay_state=Some("{\"nativeStopReason\":\"stop\"}"),
  )
  assert_eq(
    message.source,
    @llm.Model(
      "deepseek",
      "deepseek-chat",
      Some("{\"nativeStopReason\":\"stop\"}"),
    ),
  )
  let bare = @llm.create_assistant_message(
    id=@llm.message_id("a2"),
    content=[],
    provider="deepseek",
    model="deepseek-chat",
  )
  assert_eq(bare.source, @llm.Model("deepseek", "deepseek-chat", None))
}
