// Blackbox tests for the llm message vocabulary.
// Behavior cases mirror the TS originals:
// - `packages/llm/llm/tests/content.spec.ts` (including the
//   `projectToolUpdates` suite added by the 0.2.1-rc.2 sync)
// - `packages/llm/llm/tests/message.spec.ts`
//
// Cases that cannot exist in MoonBit, declared here rather than silently
// skipped:
// - Every `Object.isFrozen` / deep-freeze assertion (`message.spec.ts`,
//   `content.spec.ts`): MoonBit structs are immutably shaped and constructors
//   copy the caller's content array, so freeze state is not observable. The
//   port asserts the observable remainder: value equality and the copy
//   (constructor-time mutation cases).
// - Object-identity assertions (`toBe`, e.g. `projected[0]).toBe(messages[0]`)`,
//   `projected.tools).toBe(tools)`): JS reference identity has no MoonBit
//   counterpart; the port asserts value equality, which is the strongest
//   remaining claim (`content.mbt` header).
// - `tests/service.spec.ts` tool-update / tool-history dispatch cases and the
//   `ConfigureCall` preparation cases: they drive `LlmRuntime`, which the
//   port deliberately does not build (the agent loop talks to a host-supplied
//   `LlmSeam`). The behavior those cases check is projection behavior, covered
//   here by the `project_tool_updates` unit cases; the configuration-function
//   composition contract is covered in `call_config_test.mbt`.
// - `expectTypeOf` type-level assertions (`message.spec.ts`): TypeScript
//   typing facts, not runtime behavior.

///|
fn image_ref(bytes : Int) -> @llm.ImageAttachmentRef {
  {
    attachment_id: "sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
    media_type: @llm.Png,
    bytes,
    width: 1,
    height: 1,
    name: None,
    original_dimensions: None,
  }
}

///|
fn image_block(bytes : Int, offloaded? : Bool = false) -> @llm.ContentBlock {
  @llm.Image({ attachment: image_ref(bytes), offloaded, })
}

///|
/// The stand-in for the specs' producer-declared `{ kind: 'test' }` source.
fn plugin_source() -> @llm.MessageSource {
  @llm.Named("test", @llm.Undeclared)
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
fn prompt_message() -> @llm.Message {
  user_message([@llm.Text({ text: "hi", })])
}

///|
fn developer_message(
  id : String,
  content : Array[@llm.ContentBlock],
) -> @llm.Message {
  @llm.create_developer_message(
    id=@llm.message_id(id),
    content~,
    source=plugin_source(),
  )
}

///|
fn tool_message(content : Array[@llm.ContentBlock]) -> @llm.Message {
  @llm.create_tool_result_message(id=@llm.message_id("t"), input={
    call_id: @llm.tool_call_id("shot"),
    content,
    is_error: false,
  })
}

///|
fn file_ref() -> @llm.FileAttachmentRef {
  { attachment_id: "sha256:bbbbbbbbbbbb", name: "notes.txt", bytes: 3, }
}

///|
/// The durable message inside one request message, or a loud failure.
fn durable_of(message : @llm.RequestMessage) -> @llm.Message {
  match message {
    @llm.Durable(durable) => durable
    @llm.RequestOnlyUser(_) => abort("expected a durable request message")
  }
}

///|
fn file_block(name : String) -> @llm.ContentBlock {
  @llm.File({
    attachment: { attachment_id: "sha256:cccccccccccc", name, bytes: 3, },
  })
}

///|
test "required_image_offload visits image occurrences in user and tool messages in message order (content.spec.ts:41)" {
  let seen : Array[Int] = []
  let messages : Array[@llm.RequestMessage] = [
    @llm.Durable(user_message([@llm.Text({ text: "before", }), image_block(1)])),
    @llm.Durable(tool_message([@llm.Text({ text: "x", }), image_block(2)])),
    @llm.Durable(tool_message([image_block(4)])),
    @llm.Durable(user_message([image_block(3)])),
  ]
  let count = @llm.required_image_offload(
    messages,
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
test "project_offloaded_images keeps request-only inputs identity-free when replacing image content (content.spec.ts:66)" {
  let input : @llm.RequestMessage = @llm.RequestOnlyUser([
    image_block(3, offloaded=true),
  ])
  let placeholder = @llm.project_offloaded_images([input], _ => "[omitted]")
  assert_eq(placeholder, [
    @llm.RequestOnlyUser([@llm.Text({ text: "[omitted]", })]),
  ])
  let text_only = @llm.project_images_for_text_model([input])
  assert_eq(text_only, [
    @llm.RequestOnlyUser([
      @llm.Text({
        text: "[image omitted because this model accepts text only; attachment sha256:aaaaaaaa]",
      }),
    ]),
  ])
  // The caller's input value is untouched.
  assert_eq(input, @llm.RequestOnlyUser([image_block(3, offloaded=true)]))
}

///|
test "project_offloaded_images keeps messages without offloaded occurrences" {
  let messages : Array[@llm.RequestMessage] = [
    @llm.Durable(user_message([image_block(300)])),
  ]
  let projected = @llm.project_offloaded_images(messages, _ => "[omitted]")
  assert_eq(projected, messages)
}

///|
test "project_offloaded_images replaces marked user and tool occurrences with route placeholders (content.spec.ts:89)" {
  let messages : Array[@llm.RequestMessage] = [
    @llm.Durable(tool_message([image_block(3, offloaded=true)])),
    @llm.Durable(user_message([image_block(3, offloaded=true), image_block(3)])),
  ]
  let projected = @llm.project_offloaded_images(messages, attachment => {
    "[omitted]:\{attachment.bytes}"
  })
  assert_eq(
    projected[0],
    @llm.Durable(tool_message([@llm.Text({ text: "[omitted]:3", })])),
  )
  assert_eq(
    projected[1],
    @llm.Durable(
      user_message([@llm.Text({ text: "[omitted]:3", }), image_block(3)]),
    ),
  )
  // The durable input is not mutated.
  assert_eq(durable_of(projected[1]).content[1], image_block(3))
}

///|
test "project_offloaded_images keeps unchanged tool content while replacing a later image (content.spec.ts:104)" {
  let unchanged = @llm.Durable(tool_message([@llm.Text({ text: "kept", })]))
  let messages : Array[@llm.RequestMessage] = [
    unchanged,
    @llm.Durable(user_message([image_block(3, offloaded=true)])),
  ]
  let projected = @llm.project_offloaded_images(messages, _ => "[omitted]")
  assert_eq(projected[0], unchanged)
  assert_eq(
    projected[1],
    @llm.Durable(user_message([@llm.Text({ text: "[omitted]", })])),
  )
}

///|
fn offload_request(
  lengths : Array[Int],
  offloaded : Array[Int],
) -> Array[@llm.RequestMessage] {
  let content : Array[@llm.ContentBlock] = []
  for index, bytes in lengths {
    content.push(image_block(bytes, offloaded=offloaded.contains(index)))
  }
  [@llm.Durable(user_message(content))]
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
test "project_images_for_text_model returns image-free history unchanged (content.spec.ts:270)" {
  let text_only : Array[@llm.RequestMessage] = [
    @llm.Durable(user_message([@llm.Text({ text: "plain", })])),
  ]
  assert_eq(@llm.project_images_for_text_model(text_only), text_only)
  let results : Array[@llm.RequestMessage] = [
    @llm.Durable(tool_message(durable_of(text_only[0]).content)),
  ]
  assert_eq(@llm.project_images_for_text_model(results), results)
}

///|
test "project_images_for_text_model replaces direct images while retaining unaffected messages (content.spec.ts:281)" {
  let omitted = "[image omitted because this model accepts text only; attachment sha256:aaaaaaaa]"
  let plain = user_message([@llm.Text({ text: "plain", })])
  let unchanged_tool = tool_message([@llm.Text({ text: "unchanged", })])
  let visual = user_message([@llm.Text({ text: "lead", }), image_block(3)])
  let visual_tool = tool_message([
    @llm.Text({ text: "before", }),
    image_block(3),
    @llm.Text({ text: "after", }),
  ])
  let messages : Array[@llm.RequestMessage] = [
    @llm.Durable(plain),
    @llm.Durable(visual),
    @llm.Durable(unchanged_tool),
    @llm.Durable(visual_tool),
  ]
  let projected = @llm.project_images_for_text_model(messages)
  assert_eq(projected[0], @llm.Durable(plain))
  assert_eq(
    projected[1],
    @llm.Durable(
      user_message([@llm.Text({ text: "lead", }), @llm.Text({ text: omitted, })]),
    ),
  )
  assert_eq(projected[2], @llm.Durable(unchanged_tool))
  assert_eq(
    projected[3],
    @llm.Durable(
      tool_message([
        @llm.Text({ text: "before", }),
        @llm.Text({ text: omitted, }),
        @llm.Text({ text: "after", }),
      ]),
    ),
  )
}

///|
test "content_has_file detects file blocks anywhere in message content (content.spec.ts:329)" {
  assert_false(@llm.content_has_file([@llm.Text({ text: "x", })]))
  assert_true(@llm.content_has_file([file_block("a.txt")]))
}

///|
test "content_has_file observes later mutations in file-free content (content.spec.ts:347)" {
  // The JS case freezes its arrays before scanning; MoonBit has no runtime
  // freeze, so only the observable scan behavior is ported: the walk reads
  // current content on every call.
  let content : Array[@llm.ContentBlock] = [@llm.Text({ text: "plain", })]
  assert_false(@llm.content_has_file(content))
  content.push(file_block("later.txt"))
  assert_true(@llm.content_has_file(content))
  let _ = content.pop()
  assert_false(@llm.content_has_file(content))
  content.push(file_block("frozen.txt"))
  assert_true(@llm.content_has_file(content))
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
test "project_files_to_text keeps request-only inputs identity-free when replacing file content (content.spec.ts:329)" {
  let block = file_block("review.txt")
  let input : @llm.RequestMessage = @llm.RequestOnlyUser([block])
  let projected = @llm.project_files_to_text([input], _ => {
    Some("/copies/review.txt")
  })
  assert_eq(projected, [
    @llm.RequestOnlyUser([
      @llm.Text({
        text: "[File \"review.txt\" (3 bytes, sha256:cccccccc): verbatim read-only copy saved at \"/copies/review.txt\". Read that path with your file tools when its contents are needed; copy it to a writable location before modifying it. When delegating file work, include this saved path in the delegation prompt; only subagents sharing this execution environment can read it.]",
      }),
    ]),
  ])
  // The caller's input value is untouched.
  assert_eq(input, @llm.RequestOnlyUser([block]))
}

///|
test "project_files_to_text replaces every file occurrence and keeps file-free history identical (content.spec.ts:371)" {
  let plain = user_message([@llm.Text({ text: "hi", })])
  let resolve : (@llm.FileAttachmentRef) -> String? = attachment => {
    Some("/copies/\{attachment.name}")
  }
  assert_eq(@llm.project_files_to_text([@llm.Durable(plain)], resolve), [
    @llm.Durable(plain),
  ])
  let messages : Array[@llm.RequestMessage] = [
    @llm.Durable(plain),
    @llm.Durable(
      user_message([file_block("top.csv"), @llm.Text({ text: "keep", })]),
    ),
    @llm.Durable(tool_message([file_block("nested.csv")])),
  ]
  let projected = @llm.project_files_to_text(messages, resolve)
  assert_eq(durable_of(projected[1]).content, [
    @llm.Text({
      text: "[File \"top.csv\" (3 bytes, sha256:cccccccc): verbatim read-only copy saved at \"/copies/top.csv\". Read that path with your file tools when its contents are needed; copy it to a writable location before modifying it. When delegating file work, include this saved path in the delegation prompt; only subagents sharing this execution environment can read it.]",
    }),
    @llm.Text({ text: "keep", }),
  ])
  assert_eq(durable_of(projected[2]).content, [
    @llm.Text({
      text: "[File \"nested.csv\" (3 bytes, sha256:cccccccc): verbatim read-only copy saved at \"/copies/nested.csv\". Read that path with your file tools when its contents are needed; copy it to a writable location before modifying it. When delegating file work, include this saved path in the delegation prompt; only subagents sharing this execution environment can read it.]",
    }),
  ])
  // The durable messages are untouched: projection returns copies.
  assert_eq(durable_of(messages[1]).content[0] is @llm.File(_), true)
  assert_eq(durable_of(messages[2]).content[0] is @llm.File(_), true)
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

// --- projectToolUpdates (content.spec.ts:389-501) ---

///|
fn search_tool(defer_loading? : Bool = false) -> @llm.ToolSchema {
  {
    defer_loading,
    name: "search",
    description: "Search",
    parameters: Json::object({}),
  }
}

///|
fn fetch_tool(defer_loading? : Bool = false) -> @llm.ToolSchema {
  {
    defer_loading,
    name: "fetch",
    description: "Fetch",
    parameters: Json::object({}),
  }
}

///|
fn developer_contents(
  messages : Array[@llm.RequestMessage],
) -> Array[Array[@llm.ContentBlock]] {
  let out : Array[Array[@llm.ContentBlock]] = []
  for message in messages {
    match message {
      @llm.Durable(durable) =>
        if durable.role == @llm.Developer {
          out.push(durable.content)
        }
      @llm.RequestOnlyUser(_) => ()
    }
  }
  out
}

///|
test "project_tool_updates returns the input history and tools when nothing is projected (content.spec.ts:398)" {
  let messages : Array[@llm.RequestMessage] = [@llm.Durable(prompt_message())]
  let tools = [search_tool()]
  let projected = @llm.project_tool_updates(
    messages,
    tools,
    Some(@llm.ToolUpdate::InHistory),
    history=Some({ tools, updates: [], }),
  )
  assert_eq(projected.messages, messages)
  assert_eq(projected.tools, tools)
  let unsupported = @llm.project_tool_updates(messages, tools, None)
  assert_eq(unsupported.messages, messages)
}

///|
test "project_tool_updates strips deferred loading and developer updates when the route declares no mode (content.spec.ts:407)" {
  let added = developer_message("d1", [@llm.ToolAddition("fetch")])
  let history : @llm.ToolHistory = {
    tools: [search_tool()],
    updates: [{ message_id: added.id, additions: [fetch_tool()], }],
  }
  let deferred = [search_tool(), fetch_tool(defer_loading=true)]
  let projected = @llm.project_tool_updates(
    [
      @llm.Durable(prompt_message()),
      @llm.Durable(added),
      @llm.Durable(prompt_message()),
    ],
    deferred,
    None,
    history=Some(history),
  )
  assert_eq(projected.tools, [search_tool(), fetch_tool()])
  assert_eq(projected.messages, [
    @llm.Durable(prompt_message()),
    @llm.Durable(prompt_message()),
  ])
  // Plain tools pass through unchanged; absent tools stay absent.
  let plain = [search_tool(), fetch_tool()]
  assert_eq(
    @llm.project_tool_updates(
      [@llm.Durable(prompt_message())],
      plain,
      None,
      history=Some(history),
    ).tools,
    plain,
  )
  assert_eq(
    @llm.project_tool_updates(
      [@llm.Durable(prompt_message())],
      [],
      None,
      history=Some(history),
    ).tools,
    [],
  )
}

///|
test "project_tool_updates activates explicitly deferred baseline tools on in-history routes (content.spec.ts:425)" {
  let deferred = search_tool(defer_loading=true)
  let added = developer_message("d1", [@llm.ToolAddition("search")])
  let duplicate = developer_message("d2", [@llm.ToolAddition("search")])
  let removed = developer_message("d3", [@llm.ToolRemoval("search")])
  let restored = developer_message("d4", [@llm.ToolAddition("search")])
  let history : @llm.ToolHistory = {
    tools: [deferred],
    updates: [
      { message_id: added.id, additions: [deferred], },
      { message_id: duplicate.id, additions: [deferred], },
      { message_id: removed.id, additions: [], },
      { message_id: restored.id, additions: [deferred], },
    ],
  }
  let projected = @llm.project_tool_updates(
    [
      @llm.Durable(prompt_message()),
      @llm.Durable(added),
      @llm.Durable(duplicate),
      @llm.Durable(removed),
      @llm.Durable(restored),
    ],
    [deferred],
    Some(@llm.ToolUpdate::InHistory),
    history=Some(history),
  )
  assert_eq(projected.tools, [deferred])
  assert_eq(projected.messages, [
    @llm.Durable(prompt_message()),
    @llm.Durable(added),
    @llm.Durable(removed),
    @llm.Durable(restored),
  ])
}

///|
test "project_tool_updates activates explicitly deferred baseline tools on addition-only routes (content.spec.ts:425)" {
  let deferred = search_tool(defer_loading=true)
  let added = developer_message("d1", [@llm.ToolAddition("search")])
  let duplicate = developer_message("d2", [@llm.ToolAddition("search")])
  let removed = developer_message("d3", [@llm.ToolRemoval("search")])
  let restored = developer_message("d4", [@llm.ToolAddition("search")])
  let history : @llm.ToolHistory = {
    tools: [deferred],
    updates: [
      { message_id: added.id, additions: [deferred], },
      { message_id: duplicate.id, additions: [deferred], },
      { message_id: removed.id, additions: [], },
      { message_id: restored.id, additions: [deferred], },
    ],
  }
  let projected = @llm.project_tool_updates(
    [
      @llm.Durable(prompt_message()),
      @llm.Durable(added),
      @llm.Durable(duplicate),
      @llm.Durable(removed),
      @llm.Durable(restored),
    ],
    [deferred],
    Some(@llm.ToolUpdate::AdditionOnly),
    history=Some(history),
  )
  assert_eq(projected.tools, [search_tool()])
  assert_eq(projected.messages, [@llm.Durable(prompt_message())])
}

///|
test "project_tool_updates uses current declarations without updates when history is missing or the prefix omits an update (content.spec.ts:447)" {
  let added = developer_message("d1", [@llm.ToolAddition("fetch")])
  let history : @llm.ToolHistory = {
    tools: [search_tool()],
    updates: [{ message_id: added.id, additions: [fetch_tool()], }],
  }
  let tools = [search_tool(), fetch_tool()]
  let missing = @llm.project_tool_updates(
    [@llm.Durable(prompt_message()), @llm.Durable(added)],
    tools,
    Some(@llm.ToolUpdate::InHistory),
  )
  assert_eq(missing.tools, tools)
  assert_eq(missing.messages, [@llm.Durable(prompt_message())])
  let prefix = @llm.project_tool_updates(
    [@llm.Durable(prompt_message())],
    tools,
    Some(@llm.ToolUpdate::InHistory),
    history=Some(history),
  )
  assert_eq(prefix.tools, tools)
  assert_eq(prefix.messages, [@llm.Durable(prompt_message())])
}

///|
test "project_tool_updates omits updates from an earlier declaration series (content.spec.ts:459)" {
  let earlier = developer_message("d1", [@llm.ToolAddition("search")])
  let current = developer_message("d2", [@llm.ToolAddition("fetch")])
  let history : @llm.ToolHistory = {
    tools: [search_tool()],
    updates: [{ message_id: current.id, additions: [fetch_tool()], }],
  }
  let projected = @llm.project_tool_updates(
    [
      @llm.Durable(prompt_message()),
      @llm.Durable(earlier),
      @llm.Durable(current),
    ],
    [search_tool(), fetch_tool()],
    Some(@llm.ToolUpdate::InHistory),
    history=Some(history),
  )
  assert_eq(projected.messages, [
    @llm.Durable(prompt_message()),
    @llm.Durable(current),
  ])
  assert_eq(projected.tools, [search_tool(), fetch_tool(defer_loading=true)])
}

///|
test "project_tool_updates defers historical additions and retains removed definitions for in-history routes (content.spec.ts:471)" {
  let added = developer_message("d1", [
    @llm.ToolAddition("fetch"),
    @llm.Text({ text: "fetch is available", }),
  ])
  let removed = developer_message("d2", [@llm.ToolRemoval("search")])
  let history : @llm.ToolHistory = {
    tools: [search_tool()],
    updates: [
      { message_id: added.id, additions: [fetch_tool()], },
      { message_id: removed.id, additions: [], },
    ],
  }
  let projected = @llm.project_tool_updates(
    [
      @llm.Durable(prompt_message()),
      @llm.Durable(added),
      @llm.Durable(prompt_message()),
      @llm.Durable(removed),
      @llm.Durable(prompt_message()),
    ],
    [fetch_tool()],
    Some(@llm.ToolUpdate::InHistory),
    history=Some(history),
  )
  assert_eq(projected.tools, [search_tool(), fetch_tool(defer_loading=true)])
  assert_eq(projected.messages[1], @llm.Durable(added))
  assert_eq(developer_contents(projected.messages), [
    [@llm.ToolAddition("fetch"), @llm.Text({ text: "fetch is available", })],
    [@llm.ToolRemoval("search")],
  ])
}

///|
test "project_tool_updates omits removed definitions and removal blocks for addition-only routes (content.spec.ts:487)" {
  let swapped = developer_message("d1", [
    @llm.ToolAddition("fetch"),
    @llm.ToolRemoval("search"),
  ])
  let removed = developer_message("d2", [@llm.ToolRemoval("fetch")])
  let history : @llm.ToolHistory = {
    tools: [search_tool()],
    updates: [
      { message_id: swapped.id, additions: [fetch_tool()], },
      { message_id: removed.id, additions: [], },
    ],
  }
  let projected = @llm.project_tool_updates(
    [
      @llm.Durable(prompt_message()),
      @llm.Durable(swapped),
      @llm.Durable(prompt_message()),
      @llm.Durable(removed),
      @llm.Durable(prompt_message()),
    ],
    [],
    Some(@llm.ToolUpdate::AdditionOnly),
    history=Some(history),
  )
  assert_eq(projected.tools, [])
  assert_eq(projected.messages, [
    @llm.Durable(prompt_message()),
    @llm.Durable(prompt_message()),
    @llm.Durable(prompt_message()),
  ])
  // A rebuilt baseline already declares the fetched tool: the prefix changes
  // and the recorded addition blocks disappear with it.
  let partial = @llm.project_tool_updates(
    [
      @llm.Durable(prompt_message()),
      @llm.Durable(swapped),
      @llm.Durable(prompt_message()),
    ],
    [fetch_tool()],
    Some(@llm.ToolUpdate::AdditionOnly),
    history=Some({ tools: [search_tool()], updates: [history.updates[0]], }),
  )
  assert_eq(partial.tools, [fetch_tool()])
  assert_eq(partial.messages, [
    @llm.Durable(prompt_message()),
    @llm.Durable(prompt_message()),
  ])
}

///|
test "project_tool_updates re-offers an unchanged restored tool through its recorded blocks (content.spec.ts:514)" {
  let removed = developer_message("d1", [@llm.ToolRemoval("search")])
  let restored = developer_message("d2", [@llm.ToolAddition("search")])
  let history : @llm.ToolHistory = {
    tools: [search_tool(), fetch_tool()],
    updates: [
      { message_id: removed.id, additions: [], },
      { message_id: restored.id, additions: [search_tool()], },
    ],
  }
  let messages : Array[@llm.RequestMessage] = [
    @llm.Durable(prompt_message()),
    @llm.Durable(removed),
    @llm.Durable(prompt_message()),
    @llm.Durable(restored),
    @llm.Durable(prompt_message()),
  ]
  let in_history = @llm.project_tool_updates(
    messages,
    [search_tool(), fetch_tool()],
    Some(@llm.ToolUpdate::InHistory),
    history=Some(history),
  )
  assert_eq(in_history.tools, [search_tool(), fetch_tool()])
  assert_eq(developer_contents(in_history.messages), [
    [@llm.ToolRemoval("search")],
    [@llm.ToolAddition("search")],
  ])
  let addition_only = @llm.project_tool_updates(
    messages,
    [search_tool(), fetch_tool()],
    Some(@llm.ToolUpdate::AdditionOnly),
    history=Some(history),
  )
  assert_eq(addition_only.tools, [fetch_tool(), search_tool(defer_loading=true)])
  assert_eq(developer_contents(addition_only.messages), [
    [@llm.ToolAddition("search")],
  ])
}

///|
test "project_tool_updates declares a deferred tool once across removal and re-addition (content.spec.ts:534)" {
  let added = developer_message("d1", [@llm.ToolAddition("fetch")])
  let removed = developer_message("d2", [@llm.ToolRemoval("fetch")])
  let restored = developer_message("d3", [@llm.ToolAddition("fetch")])
  let history : @llm.ToolHistory = {
    tools: [search_tool()],
    updates: [
      { message_id: added.id, additions: [fetch_tool()], },
      { message_id: removed.id, additions: [], },
      { message_id: restored.id, additions: [fetch_tool()], },
    ],
  }
  let messages : Array[@llm.RequestMessage] = [
    @llm.Durable(prompt_message()),
    @llm.Durable(added),
    @llm.Durable(prompt_message()),
    @llm.Durable(removed),
    @llm.Durable(prompt_message()),
    @llm.Durable(restored),
    @llm.Durable(prompt_message()),
  ]
  let in_history = @llm.project_tool_updates(
    messages,
    [search_tool(), fetch_tool()],
    Some(@llm.ToolUpdate::InHistory),
    history=Some(history),
  )
  assert_eq(in_history.tools, [search_tool(), fetch_tool(defer_loading=true)])
  assert_eq(developer_contents(in_history.messages).length(), 3)
  let addition_only = @llm.project_tool_updates(
    messages,
    [search_tool(), fetch_tool()],
    Some(@llm.ToolUpdate::AdditionOnly),
    history=Some(history),
  )
  assert_eq(developer_contents(addition_only.messages), [
    [@llm.ToolAddition("fetch")],
  ])
}

// --- content.spec.ts cases added by the 0.2.3-alpha.2 sync ---

///|
/// A tool schema with a free-form name and the empty parameter object the
/// specs use.
fn named_tool(name : String) -> @llm.ToolSchema {
  {
    defer_loading: false,
    name,
    description: name,
    parameters: Json::object({}),
  }
}

///|
test "project_tool_updates rebuilds when adding the first tools to an empty set (content.spec.ts:461, removed=false)" {
  let added = developer_message("d1", [
    @llm.ToolAddition("fetch"),
    @llm.Text({ text: "Keep this guidance.", }),
  ])
  let later = developer_message("d2", [@llm.ToolAddition("search")])
  let history : @llm.ToolHistory = {
    tools: [],
    updates: [
      { message_id: added.id, additions: [fetch_tool()], },
      { message_id: later.id, additions: [search_tool()], },
    ],
  }
  let messages : Array[@llm.RequestMessage] = [
    @llm.Durable(prompt_message()),
    @llm.Durable(added),
    @llm.Durable(prompt_message()),
    @llm.Durable(later),
  ]
  let projected = @llm.project_tool_updates(
    messages,
    [fetch_tool(), search_tool()],
    Some(@llm.ToolUpdate::AdditionOnly),
    history=Some(history),
  )
  assert_eq(projected.tools, [fetch_tool(), search_tool(defer_loading=true)])
  assert_eq(developer_contents(projected.messages), [
    [@llm.Text({ text: "Keep this guidance.", })],
    [@llm.ToolAddition("search")],
  ])
  // The same request on an in-history route keeps its recorded blocks.
  let in_history = @llm.project_tool_updates(
    messages,
    [fetch_tool(), search_tool()],
    Some(@llm.ToolUpdate::InHistory),
    history=Some(history),
  )
  assert_true(developer_contents(in_history.messages).contains(added.content))
}

///|
test "project_tool_updates rebuilds when adding the first tools after a baseline removal (content.spec.ts:461, removed=true)" {
  let removal = developer_message("d0", [@llm.ToolRemoval("search")])
  let added = developer_message("d1", [
    @llm.ToolAddition("fetch"),
    @llm.Text({ text: "Keep this guidance.", }),
  ])
  let later = developer_message("d2", [@llm.ToolAddition("search")])
  let history : @llm.ToolHistory = {
    tools: [search_tool()],
    updates: [
      { message_id: removal.id, additions: [], },
      { message_id: added.id, additions: [fetch_tool()], },
      { message_id: later.id, additions: [search_tool()], },
    ],
  }
  let projected = @llm.project_tool_updates(
    [
      @llm.Durable(prompt_message()),
      @llm.Durable(removal),
      @llm.Durable(added),
      @llm.Durable(prompt_message()),
      @llm.Durable(later),
    ],
    [fetch_tool(), search_tool()],
    Some(@llm.ToolUpdate::AdditionOnly),
    history=Some(history),
  )
  assert_eq(projected.tools, [fetch_tool(), search_tool(defer_loading=true)])
  assert_eq(developer_contents(projected.messages), [
    [@llm.Text({ text: "Keep this guidance.", })],
    [@llm.ToolAddition("search")],
  ])
}

///|
test "project_tool_updates keeps additions deferred when an unactivated deferred declaration exists (content.spec.ts:493)" {
  let deferred = search_tool(defer_loading=true)
  let added = developer_message("d1", [@llm.ToolAddition("fetch")])
  let messages : Array[@llm.RequestMessage] = [
    @llm.Durable(prompt_message()),
    @llm.Durable(added),
  ]
  let projected = @llm.project_tool_updates(
    messages,
    [deferred, fetch_tool()],
    Some(@llm.ToolUpdate::AdditionOnly),
    history=Some({
      tools: [deferred],
      updates: [{ message_id: added.id, additions: [fetch_tool()], }],
    }),
  )
  assert_eq(projected.tools, [deferred, fetch_tool(defer_loading=true)])
  assert_eq(projected.messages, messages)
}

///|
test "project_tool_updates rebases on a baseline removal and defers additions after the reset (content.spec.ts:618)" {
  let later = named_tool("later")
  let added = developer_message("d1", [
    @llm.ToolAddition("fetch"),
    @llm.Text({ text: "Keep this guidance.", }),
  ])
  let removed = developer_message("d2", [
    @llm.ToolRemoval("search"),
    @llm.Text({ text: "Keep this too.", }),
  ])
  let next = developer_message("d3", [@llm.ToolAddition("later")])
  let history : @llm.ToolHistory = {
    tools: [search_tool()],
    updates: [
      { message_id: added.id, additions: [fetch_tool()], },
      { message_id: removed.id, additions: [], },
      { message_id: next.id, additions: [later], },
    ],
  }
  let projected = @llm.project_tool_updates(
    [
      @llm.Durable(prompt_message()),
      @llm.Durable(added),
      @llm.Durable(prompt_message()),
      @llm.Durable(removed),
      @llm.Durable(prompt_message()),
      @llm.Durable(next),
    ],
    [fetch_tool(), later],
    Some(@llm.ToolUpdate::AdditionOnly),
    history=Some(history),
  )
  assert_eq(projected.tools, [fetch_tool(), { ..later, defer_loading: true, }])
  assert_eq(developer_contents(projected.messages), [
    [@llm.Text({ text: "Keep this guidance.", })],
    [@llm.Text({ text: "Keep this too.", })],
    [@llm.ToolAddition("later")],
  ])
  // The last developer message is untouched.
  assert_eq(projected.messages[5], @llm.Durable(next))
}

///|
test "project_tool_updates rebuilds after removing a later-activated tool (content.spec.ts:638, replacement=false)" {
  let retained = named_tool("retained")
  let later = named_tool("later")
  let added = developer_message("d1", [
    @llm.ToolAddition("fetch"),
    @llm.ToolAddition("retained"),
  ])
  let swapped = developer_message("d2", [@llm.ToolRemoval("fetch")])
  let next = developer_message("d3", [@llm.ToolAddition("later")])
  let history : @llm.ToolHistory = {
    tools: [search_tool()],
    updates: [
      { message_id: added.id, additions: [fetch_tool(), retained], },
      { message_id: swapped.id, additions: [], },
      { message_id: next.id, additions: [later], },
    ],
  }
  let projected = @llm.project_tool_updates(
    [
      @llm.Durable(prompt_message()),
      @llm.Durable(added),
      @llm.Durable(prompt_message()),
      @llm.Durable(swapped),
      @llm.Durable(next),
    ],
    [search_tool(), retained, later],
    Some(@llm.ToolUpdate::AdditionOnly),
    history=Some(history),
  )
  assert_eq(projected.tools, [
    search_tool(),
    retained,
    { ..later, defer_loading: true, },
  ])
  assert_eq(projected.messages[0], @llm.Durable(prompt_message()))
  assert_eq(developer_contents(projected.messages), [
    [@llm.ToolAddition("later")],
  ])
}

///|
test "project_tool_updates rebuilds after removing a later-activated tool (content.spec.ts:638, replacement=true)" {
  let replacement = named_tool("replacement")
  let retained = named_tool("retained")
  let later = named_tool("later")
  let added = developer_message("d1", [
    @llm.ToolAddition("fetch"),
    @llm.ToolAddition("retained"),
  ])
  let swapped = developer_message("d2", [
    @llm.ToolAddition("replacement"),
    @llm.ToolRemoval("fetch"),
  ])
  let next = developer_message("d3", [@llm.ToolAddition("later")])
  let history : @llm.ToolHistory = {
    tools: [search_tool()],
    updates: [
      { message_id: added.id, additions: [fetch_tool(), retained], },
      { message_id: swapped.id, additions: [replacement], },
      { message_id: next.id, additions: [later], },
    ],
  }
  let projected = @llm.project_tool_updates(
    [
      @llm.Durable(prompt_message()),
      @llm.Durable(added),
      @llm.Durable(prompt_message()),
      @llm.Durable(swapped),
      @llm.Durable(next),
    ],
    [search_tool(), retained, replacement, later],
    Some(@llm.ToolUpdate::AdditionOnly),
    history=Some(history),
  )
  assert_eq(projected.tools, [
    search_tool(),
    retained,
    replacement,
    { ..later, defer_loading: true, },
  ])
  assert_eq(developer_contents(projected.messages), [
    [@llm.ToolAddition("later")],
  ])
}

///|
test "project_tool_updates preserves explicitly deferred baseline activation across a reset (content.spec.ts:660, activated=false)" {
  let deferred = { ..named_tool("pending"), defer_loading: true, }
  let swapped = developer_message("d1", [
    @llm.ToolRemoval("search"),
    @llm.ToolAddition("fetch"),
  ])
  let history : @llm.ToolHistory = {
    tools: [search_tool(), deferred],
    updates: [{ message_id: swapped.id, additions: [fetch_tool()], }],
  }
  let messages : Array[@llm.RequestMessage] = [
    @llm.Durable(prompt_message()),
    @llm.Durable(swapped),
  ]
  let projected = @llm.project_tool_updates(
    messages,
    [fetch_tool(), deferred],
    Some(@llm.ToolUpdate::AdditionOnly),
    history=Some(history),
  )
  assert_eq(projected.tools, [deferred, fetch_tool()])
  assert_eq(developer_contents(projected.messages), [])
  // Re-offering the deferred tool keeps the same declarations but offers it.
  let reoffered = developer_message("d2", [@llm.ToolAddition("pending")])
  let later = @llm.project_tool_updates(
    [
      @llm.Durable(prompt_message()),
      @llm.Durable(swapped),
      @llm.Durable(reoffered),
    ],
    [fetch_tool(), deferred],
    Some(@llm.ToolUpdate::AdditionOnly),
    history=Some({
      tools: history.tools,
      updates: [
        { message_id: swapped.id, additions: [fetch_tool()], },
        { message_id: reoffered.id, additions: [deferred], },
      ],
    }),
  )
  assert_eq(later.tools, projected.tools)
  assert_eq(developer_contents(later.messages), [[@llm.ToolAddition("pending")]])
}

///|
test "project_tool_updates preserves explicitly deferred baseline activation across a reset (content.spec.ts:660, activated=true)" {
  let deferred = { ..named_tool("pending"), defer_loading: true, }
  let activate = developer_message("d0", [@llm.ToolAddition("pending")])
  let swapped = developer_message("d1", [
    @llm.ToolRemoval("search"),
    @llm.ToolAddition("fetch"),
  ])
  let history : @llm.ToolHistory = {
    tools: [search_tool(), deferred],
    updates: [
      { message_id: activate.id, additions: [deferred], },
      { message_id: swapped.id, additions: [fetch_tool()], },
    ],
  }
  let projected = @llm.project_tool_updates(
    [
      @llm.Durable(prompt_message()),
      @llm.Durable(activate),
      @llm.Durable(swapped),
    ],
    [fetch_tool(), deferred],
    Some(@llm.ToolUpdate::AdditionOnly),
    history=Some(history),
  )
  assert_eq(projected.tools, [named_tool("pending"), fetch_tool()])
  assert_eq(developer_contents(projected.messages), [])
  let reoffered = developer_message("d2", [@llm.ToolAddition("pending")])
  let later = @llm.project_tool_updates(
    [
      @llm.Durable(prompt_message()),
      @llm.Durable(activate),
      @llm.Durable(swapped),
      @llm.Durable(reoffered),
    ],
    [fetch_tool(), deferred],
    Some(@llm.ToolUpdate::AdditionOnly),
    history=Some({
      tools: history.tools,
      updates: [
        { message_id: activate.id, additions: [deferred], },
        { message_id: swapped.id, additions: [fetch_tool()], },
        { message_id: reoffered.id, additions: [deferred], },
      ],
    }),
  )
  assert_eq(later.tools, projected.tools)
  assert_eq(developer_contents(later.messages), [])
}

///|
test "project_tool_updates uses each rebuilt baseline to detect subsequent replacements (content.spec.ts:694)" {
  let replacement = named_tool("replacement")
  let first = developer_message("d1", [
    @llm.ToolRemoval("search"),
    @llm.ToolAddition("fetch"),
  ])
  let second = developer_message("d2", [
    @llm.ToolRemoval("fetch"),
    @llm.ToolAddition("replacement"),
  ])
  let history : @llm.ToolHistory = {
    tools: [search_tool()],
    updates: [
      { message_id: first.id, additions: [fetch_tool()], },
      { message_id: second.id, additions: [replacement], },
    ],
  }
  let projected = @llm.project_tool_updates(
    [
      @llm.Durable(prompt_message()),
      @llm.Durable(first),
      @llm.Durable(prompt_message()),
      @llm.Durable(second),
    ],
    [replacement],
    Some(@llm.ToolUpdate::AdditionOnly),
    history=Some(history),
  )
  assert_eq(projected.tools, [replacement])
  assert_eq(developer_contents(projected.messages), [])
}

// --- message.spec.ts ---

///|
test "create_developer_message detaches tool names without copying their definitions (message.spec.ts:16)" {
  let content : Array[@llm.ContentBlock] = [@llm.ToolAddition("search")]
  let message = @llm.create_developer_message(
    id=@llm.message_id("d1"),
    content~,
    source=plugin_source(),
  )
  content[0] = @llm.ToolAddition("changed")
  assert_eq(message.role, @llm.Developer)
  assert_eq(message.content, [@llm.ToolAddition("search")])
  // freezeMessage preserves the identity.
  assert_eq(@llm.freeze_message(message).id, message.id)
}

///|
test "bound_context_summary preserves summaries at the exact limit (message.spec.ts:25)" {
  let exact = "x".repeat(@llm.CONTEXT_SUMMARY_MAX_CHARS)
  assert_eq(@llm.bound_context_summary(exact), exact)
  assert_eq(
    @llm.bound_context_summary(exact + "x"),
    "x".repeat(@llm.CONTEXT_SUMMARY_MAX_CHARS - 1) + "…",
  )
}

///|
test "create_system_message preserves system-prompt attribution (message.spec.ts:33)" {
  let message = @llm.create_system_message(
    id=@llm.message_id("s1"),
    text="rule",
  )
  assert_eq(message.role, @llm.System)
  assert_eq(message.content, [@llm.Text({ text: "rule", })])
  assert_eq(message.source, @llm.SystemPrompt(@llm.system_prompt_source()))
  let empty = @llm.create_system_message(id=@llm.message_id("s2"), text="")
  assert_eq(empty.content, [])
  assert_eq(empty.source, @llm.SystemPrompt(@llm.system_prompt_source()))
}

///|
test "create_tool_result_message answers the call as a tool-role message (message.spec.ts:111)" {
  let call_id = @llm.tool_call_id("call-1")
  let message = @llm.create_tool_result_message(id=@llm.message_id("r1"), input={
    call_id,
    content: [@llm.Text({ text: "result", })],
    is_error: false,
  })
  assert_eq(message.role, @llm.Tool)
  assert_eq(message.tool_call_id, Some(call_id))
  assert_eq(message.is_error, Some(false))
  assert_eq(message.source, @llm.Tool(call_id))
  assert_eq(message.content, [@llm.Text({ text: "result", })])
}

///|
test "create_message copies the content array so caller mutation cannot leak in (message.spec.ts:53)" {
  let content : Array[@llm.ContentBlock] = [@llm.Text({ text: "before", })]
  let message = @llm.create_message(
    id=@llm.message_id("m1"),
    role=@llm.User,
    content~,
    source=plugin_source(),
  )
  content[0] = @llm.Text({ text: "after", })
  assert_eq(message.content, [@llm.Text({ text: "before", })])
  assert_eq(message.tool_call_id, None)
  assert_eq(message.is_error, None)
}

///|
test "freeze_message deep-copies content and preserves identity (message.ts freezeMessage)" {
  let message = user_message([@llm.Text({ text: "keep", })])
  let frozen = @llm.freeze_message(message)
  assert_eq(frozen.id, message.id)
  assert_eq(frozen, message)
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

// --- message.spec.ts extractTextContent suite (0.2.3-alpha.2 sync) ---

///|
test "extract_text_content preserves whitespace and empty text blocks while omitting non-text blocks (message.spec.ts:19)" {
  let content : Array[@llm.ContentBlock] = [
    @llm.Text({ text: " \talpha\n", }),
    @llm.Reasoning({ text: "private reasoning", }),
    image_block(1),
    @llm.ToolCall({
      id: @llm.tool_call_id("call"),
      name: "tool",
      arguments: "{}",
    }),
    @llm.Text({ text: "", }),
    @llm.ToolRemoval("removed"),
    @llm.Text({ text: "β \r\n", }),
  ]
  assert_eq(@llm.extract_text_content(content), " \talpha\nβ \r\n")
  assert_eq(
    @llm.extract_text_content(content, separator=""),
    " \talpha\nβ \r\n",
  )
  assert_eq(
    @llm.extract_text_content(content, separator="\n"),
    " \talpha\n\n\nβ \r\n",
  )
  assert_eq(
    @llm.extract_text_content(content, separator=" "),
    " \talpha\n  β \r\n",
  )
  assert_eq(
    @llm.extract_text_content(content, separator="::"),
    " \talpha\n::::β \r\n",
  )
}

///|
test "extract_text_content returns empty text without text blocks and keeps separators between empty blocks (message.spec.ts:46)" {
  let none : Array[@llm.ContentBlock] = []
  assert_eq(@llm.extract_text_content(none), "")
  assert_eq(
    @llm.extract_text_content(
      [@llm.Reasoning({ text: "not plain text", })],
      separator="\n",
    ),
    "",
  )
  assert_eq(
    @llm.extract_text_content(
      [
        @llm.Text({ text: "", }),
        @llm.Reasoning({ text: "ignored", }),
        @llm.Text({ text: "", }),
      ],
      separator="\n",
    ),
    "\n",
  )
}

///|
test "extract_text_content trims each text block and omits blocks left empty when trim is set (message.spec.ts:55)" {
  let content : Array[@llm.ContentBlock] = [
    @llm.Text({ text: " \talpha\n", }),
    @llm.Text({ text: "", }),
    @llm.Reasoning({ text: "ignored", }),
    @llm.Text({ text: " \n", }),
    @llm.Text({ text: "β  γ \r\n", }),
  ]
  assert_eq(
    @llm.extract_text_content(content, separator="\n\n", trim=true),
    "alpha\n\nβ  γ",
  )
  assert_eq(@llm.extract_text_content(content, trim=true), "alphaβ  γ")
  assert_eq(
    @llm.extract_text_content(
      [@llm.Text({ text: " ", })],
      separator="\n\n",
      trim=true,
    ),
    "",
  )
  // `String.prototype.trim` whitespace beyond ASCII is removed too.
  assert_eq(
    @llm.extract_text_content(
      [@llm.Text({ text: "\u{3000}spaced\u{00A0}", })],
      trim=true,
    ),
    "spaced",
  )
}

// --- request-images.ts (0.2.3-alpha.2 sync) ---

///|
fn image_ref_with(id : String, bytes : Int) -> @llm.ImageAttachmentRef {
  {
    attachment_id: id,
    media_type: @llm.Png,
    bytes,
    width: 1,
    height: 1,
    name: None,
    original_dimensions: None,
  }
}

///|
test "unique_request_image_refs keeps the first retained reference per attachment in message order (request-images.ts uniqueRequestImageRefs)" {
  let repeated = image_ref_with("sha256:first", 1)
  let second = image_ref_with("sha256:second", 2)
  let messages : Array[@llm.RequestMessage] = [
    @llm.Durable(
      user_message([
        @llm.Image({ attachment: repeated, offloaded: false, }),
        @llm.Text({ text: "between", }),
      ]),
    ),
    @llm.Durable(
      tool_message([@llm.Image({ attachment: repeated, offloaded: false, })]),
    ),
    // An offloaded occurrence contributes no reference.
    @llm.Durable(
      user_message([@llm.Image({ attachment: second, offloaded: true, })]),
    ),
    @llm.RequestOnlyUser([
      @llm.Image({ attachment: second, offloaded: false, }),
      @llm.Image({ attachment: repeated, offloaded: false, }),
    ]),
  ]
  assert_eq(@llm.unique_request_image_refs(messages), [repeated, second])
  let none : Array[@llm.RequestMessage] = [@llm.Durable(prompt_message())]
  assert_eq(@llm.unique_request_image_refs(none), [])
}

///|
test "request_image_budget_failure names the remaining offload count and its code (request-images.ts requestImageBudgetFailure)" {
  let messages : Array[@llm.RequestMessage] = [
    @llm.Durable(user_message([image_block(9), image_block(9)])),
  ]
  let budget : @llm.LlmImageRequestBudget = {
    representation: @llm.Base64,
    max_bytes: Some(12),
    max_images: None,
    byte_quantum: None,
    count_quantum: None,
  }
  let failure = @llm.request_image_budget_failure(
    messages,
    budget,
    block => block.attachment.bytes,
    "images exceed the route budget",
  )
  match failure {
    Some(failure) => {
      assert_eq(failure.code, @llm.IMAGE_OFFLOAD_REQUIRED_CODE)
      assert_eq(
        failure.message,
        "images exceed the route budget; 1 more oldest occurrence(s) must be offloaded.",
      )
      assert_eq(failure.offload_images, Some(1))
    }
    None => abort("expected an image-offload failure")
  }
  // A request inside its budget has no failure.
  let fitting : @llm.LlmImageRequestBudget = {
    representation: @llm.Base64,
    max_bytes: Some(24),
    max_images: None,
    byte_quantum: None,
    count_quantum: None,
  }
  assert_eq(
    @llm.request_image_budget_failure(
      messages,
      fitting,
      block => block.attachment.bytes,
      "images exceed the route budget",
    ),
    None,
  )
}

// --- error.ts failure classification (0.2.3-alpha.2 sync) ---

///|
test "the retry-choice table follows the built-in failure codes (error.ts RETRY_CODE_CHOICES)" {
  assert_eq(@llm.retry_code_choices(), [
    "EMPTY_RESPONSE", "MALFORMED_RESPONSE", "QUOTA", "RATE_LIMIT", "SERVER", "STREAM_CLOSED",
    "TIMEOUT", "TRANSPORT",
  ])
  for code in @llm.retry_code_choices() {
    assert_true(@llm.is_retry_choice_code(code))
    assert_true(@llm.is_builtin_failure_code(code))
  }
  assert_false(@llm.is_retry_choice_code("ABORTED"))
  assert_false(@llm.is_retry_choice_code("Overloaded_529"))
}

///|
test "the built-in failure vocabulary adds only unclassified HTTP statuses (error.ts BuiltinLlmFailureCode)" {
  for entry in @llm.builtin_failure_codes() {
    assert_true(@llm.is_builtin_failure_code(entry.code))
  }
  assert_true(@llm.is_builtin_failure_code("HTTP_529"))
  assert_true(@llm.is_builtin_failure_code("HTTP_0"))
  assert_false(@llm.is_builtin_failure_code("HTTP_"))
  assert_false(@llm.is_builtin_failure_code("HTTP_5x9"))
  assert_false(@llm.is_builtin_failure_code("Overloaded_529"))
  assert_false(@llm.is_builtin_failure_code(""))
}
