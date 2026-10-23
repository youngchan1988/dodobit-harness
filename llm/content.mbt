// Content-block structure helpers: image/file detection, deterministic
// model-facing handle texts, and request projections.
// Ported from deepseek-harness `packages/llm/llm/src/content.ts` (pure
// functions only; `resolveImageAttachmentAccess` stays out — it needs the
// attachment-store and filesystem-provider seams, a later unit).
//
// Deviations from the TS source, kept deliberate:
// - The 0.2.1-rc.2 sync removed tool-result *blocks* upstream, so the image
//   and file walks are flat: no nested-content recursion anywhere. Tool
//   results are first-class `Tool`-role messages whose own content the walks
//   visit like any other message's.
// - Request projections take `Array[RequestMessage]` (upstream widened them
//   from `Array[Message>` the same way): durable messages copy their
//   content array when it changes, identity-free `RequestOnlyUser` inputs
//   stay identity-free. Upstream's object-identity preservation
//   (`projected[0]).toBe(messages[0]`)`) is a JS reference test with no
//   MoonBit counterpart; the port compares by value (see the test header).
// - `project_tool_updates` ports `projectToolUpdates` exactly, except that
//   `tools` in and out is a plain array (empty means "no declarations")
//   where upstream uses `undefined` — the sync contract fixes this; see
//   `types.mbt` `ProjectedToolUpdates`.

///|
/// Execution-world path model tools can use to read one normalized
/// attachment. Source: `content.ts` `ImageAttachmentAccess`.
pub(all) struct ImageAttachmentAccess {
  /// Absolute path to immutable normalized bytes; read-only.
  readonly_path : String
} derive(Eq, Debug)

///|
/// Stable text shown to a model that cannot accept one durable image
/// reference. Deterministic per attachment id. Source: `content.ts`
/// `textOnlyImageText`.
pub fn text_only_image_text(attachment : ImageAttachmentRef) -> String {
  let digest = digest_prefix(attachment.attachment_id)
  "[image omitted because this model accepts text only; attachment sha256:\{digest}]"
}

///|
/// Stable model-facing handle for one exact request image: identity comes
/// from the occurrence's own durable reference, and `version` carries the
/// exact request-image dimensions shown beside the text. `access` is the
/// optional execution-world path resolved for the current tool world.
/// Source: `content.ts` `requestImageHandleText`.
pub fn request_image_handle_text(
  attachment : ImageAttachmentRef,
  version_width~ : Int,
  version_height~ : Int,
  access? : ImageAttachmentAccess? = None,
) -> String {
  let preview = "Image \{image_identity(attachment)}; request preview \{version_width}x\{version_height}px."
  match access {
    None =>
      "\{preview} It may be resized or re-encoded; source dimensions, format, and byte size may differ."
    Some(access) => preview + normalized_access_text(attachment, access)
  }
}

///|
/// Stable per-image placeholder for a request-limit omission.
/// Source: `content.ts` `offloadedImageText`.
pub fn offloaded_image_text(
  attachment : ImageAttachmentRef,
  access? : ImageAttachmentAccess? = None,
) -> String {
  let identity = "image omitted to fit request image limits; \{image_identity(attachment)}."
  match access {
    None =>
      "[\{identity} No local normalized image path is available; ask the user to attach it again if needed.]"
    Some(access) => "[\{identity}\{normalized_access_text(attachment, access)}]"
  }
}

///|
/// Stable model-facing handle for one durable file reference: the address of
/// the verbatim stored copy and the instruction to read it on demand. This
/// is the only representation a provider ever receives for a file.
/// Source: `content.ts` `fileHandleText`.
pub fn file_handle_text(
  attachment : FileAttachmentRef,
  readonly_path? : String? = None,
) -> String {
  let digest = digest_prefix(attachment.attachment_id)
  let identity = "File \{quote_json(attachment.name)} (\{attachment.bytes} bytes, sha256:\{digest})"
  match readonly_path {
    None =>
      "[\{identity} was uploaded, but the current execution environment cannot access a readable path. Report that limitation if its contents are needed; do not claim to have read it.]"
    Some(path) =>
      "[\{identity}: verbatim read-only copy saved at \{quote_json(path)}. Read that path with your file tools when its contents are needed; copy it to a writable location before modifying it. When delegating file work, include this saved path in the delegation prompt; only subagents sharing this execution environment can read it.]"
  }
}

///|
/// True when typed model content contains an image block. This is the one
/// image walk shared by every image policy (capability gating, text-only
/// serialization, compaction survey), so a consumer cannot silently diverge.
/// Source: `content.ts` `contentHasImage`.
pub fn content_has_image(content : Array[ContentBlock]) -> Bool {
  for block in content {
    match block {
      Image(_) => return true
      _ => ()
    }
  }
  false
}

///|
/// True when typed model content contains a file block. Reads current
/// content on every call without retaining scan results.
/// Source: `content.ts` `contentHasFile`.
pub fn content_has_file(content : Array[ContentBlock]) -> Bool {
  for block in content {
    match block {
      File(_) => return true
      _ => ()
    }
  }
  false
}

///|
/// The content blocks one request message contributes, durable or
/// request-only. Source: `content.ts` `RequestMessage.content`.
fn request_content(message : RequestMessage) -> Array[ContentBlock] {
  match message {
    Durable(message) => message.content
    RequestOnlyUser(content) => content
  }
}

///|
/// The conversation role one request message answers.
fn request_role(message : RequestMessage) -> Role {
  match message {
    Durable(message) => message.role
    RequestOnlyUser(_) => User
  }
}

///|
/// Visit every image occurrence of typed content in message order.
/// Source: `content.ts` `visitImageBlocks`.
fn visit_image_blocks(
  content : Array[ContentBlock],
  visit : (ImageBlock) -> Unit,
) -> Unit {
  for block in content {
    match block {
      Image(image) => visit(image)
      _ => ()
    }
  }
}

///|
/// Replace every file occurrence with handle text. Returns the input list
/// unchanged when nothing differs. Source: `content.ts`
/// `replaceFilesWithHandles`.
fn replace_files_with_handles(
  blocks : Array[ContentBlock],
  resolve_path : (FileAttachmentRef) -> String?,
) -> Array[ContentBlock] {
  let mut next : Array[ContentBlock]? = None
  for index, block in blocks {
    match block {
      File(file) => {
        if next is None {
          next = Some(prefix(blocks, index))
        }
        let text = file_handle_text(
          file.attachment,
          readonly_path=resolve_path(file.attachment),
        )
        next.unwrap().push(Text({ text, }))
      }
      _ =>
        match next {
          Some(list) => list.push(block)
          None => ()
        }
    }
  }
  match next {
    Some(list) => list
    None => blocks
  }
}

///|
/// Project request file content into deterministic handle text for every
/// model route. Unlike images, no provider receives file blocks natively, so
/// this projection is unconditional in request assembly. Source:
/// `content.ts` `projectFilesToText`.
pub fn project_files_to_text(
  messages : Array[RequestMessage],
  resolve_path : (FileAttachmentRef) -> String?,
) -> Array[RequestMessage] {
  if !messages.any(message => content_has_file(request_content(message))) {
    return messages
  }
  messages.map(message => {
    let content = replace_files_with_handles(
      request_content(message),
      resolve_path,
    )
    if content == request_content(message) {
      message
    } else {
      replace_content(message, content)
    }
  })
}

///|
/// One request message with its content replaced, preserving the durable /
/// request-only shape. Source: `content.ts` `{ ...message, content }`.
fn replace_content(
  message : RequestMessage,
  content : Array[ContentBlock],
) -> RequestMessage {
  match message {
    Durable(message) => Durable({ ..message, content, })
    RequestOnlyUser(_) => RequestOnlyUser(content)
  }
}

///|
/// Replace every offloaded occurrence with its placeholder. Source:
/// `content.ts` `replaceOffloadedImages`.
fn replace_offloaded_images(
  blocks : Array[ContentBlock],
  placeholder : (ImageAttachmentRef) -> String,
) -> Array[ContentBlock] {
  let mut next : Array[ContentBlock]? = None
  for index, block in blocks {
    match block {
      Image(image) =>
        if image.offloaded {
          if next is None {
            next = Some(prefix(blocks, index))
          }
          next.unwrap().push(Text({ text: placeholder(image.attachment), }))
        } else if next is Some(list) {
          list.push(block)
        }
      _ =>
        match next {
          Some(list) => list.push(block)
          None => ()
        }
    }
  }
  match next {
    Some(list) => list
    None => blocks
  }
}

///|
/// Project the surface's offloaded occurrences into deterministic text for
/// one request. The offloaded set is a durable surface fact, so every route
/// sends the same set; only the placeholder text is route-owned. Source:
/// `content.ts` `projectOffloadedImages`.
pub fn project_offloaded_images(
  messages : Array[RequestMessage],
  placeholder : (ImageAttachmentRef) -> String,
) -> Array[RequestMessage] {
  messages.map(message => {
    let content = replace_offloaded_images(
      request_content(message),
      placeholder,
    )
    if content == request_content(message) {
      message
    } else {
      replace_content(message, content)
    }
  })
}

///|
/// Replace every image occurrence for a text-only model with its
/// placeholder. Source: `content.ts` `replaceImagesForTextModel`.
fn replace_images_for_text_model(
  blocks : Array[ContentBlock],
) -> Array[ContentBlock] {
  let mut next : Array[ContentBlock]? = None
  for index, block in blocks {
    match block {
      Image(image) => {
        if next is None {
          next = Some(prefix(blocks, index))
        }
        next
        .unwrap()
        .push(Text({ text: text_only_image_text(image.attachment), }))
      }
      _ =>
        match next {
          Some(list) => list.push(block)
          None => ()
        }
    }
  }
  match next {
    Some(list) => list
    None => blocks
  }
}

///|
/// Project request image content into deterministic text for an exact
/// text-only model. Source: `content.ts` `projectImagesForTextModel`.
pub fn project_images_for_text_model(
  messages : Array[RequestMessage],
) -> Array[RequestMessage] {
  if !messages.any(message => content_has_image(request_content(message))) {
    return messages
  }
  messages.map(message => {
    let content = replace_images_for_text_model(request_content(message))
    if content == request_content(message) {
      message
    } else {
      replace_content(message, content)
    }
  })
}

///|
/// Base64 length of raw image bytes, including padding.
/// Source: `content.ts` `base64Length`.
fn base64_length(bytes : Int) -> Int {
  (bytes + 2) / 3 * 4
}

///|
/// Ceiling division for positive operands.
fn ceil_div(a : Int, b : Int) -> Int {
  (a + b - 1) / b
}

///|
/// Copy the first `index` blocks into a fresh array.
fn prefix(blocks : Array[ContentBlock], index : Int) -> Array[ContentBlock] {
  let out : Array[ContentBlock] = []
  for i in 0..<index {
    out.push(blocks[i])
  }
  out
}

///|
/// Number of oldest retained image occurrences one route budget removes, in
/// whole count and byte quanta, once the budget is exceeded. The result
/// depends only on the represented lengths, so every route names the count
/// the same way. Source: `content.ts` `offloadedImagePrefixCount`.
fn offloaded_image_prefix_count(
  lengths : Array[Int],
  budget : LlmImageRequestBudget,
) -> Int {
  let mut total = 0
  for bytes in lengths {
    total += bytes
  }
  let excess_count = match budget.max_images {
    Some(max) => if max < lengths.length() { lengths.length() - max } else { 0 }
    None => 0
  }
  let excess_bytes = match budget.max_bytes {
    Some(max) => if max < total { total - max } else { 0 }
    None => 0
  }
  if excess_count == 0 && excess_bytes == 0 {
    return 0
  }
  let count_quantum = budget.count_quantum.unwrap_or(1)
  let byte_quantum = budget.byte_quantum.unwrap_or(1)
  let remove_count = if excess_count == 0 {
    0
  } else {
    ceil_div(excess_count, count_quantum) * count_quantum
  }
  let remove_bytes = if excess_bytes == 0 {
    0
  } else {
    ceil_div(excess_bytes, byte_quantum) * byte_quantum
  }
  let mut count = 0
  let mut removed_bytes = 0
  for image_bytes in lengths {
    let byte_target_met = remove_bytes == 0 ||
      (if byte_quantum == 1 {
        removed_bytes >= remove_bytes
      } else {
        removed_bytes > remove_bytes
      })
    if count >= remove_count && byte_target_met {
      break
    }
    removed_bytes += image_bytes
    count += 1
  }
  count
}

///|
/// Number of oldest retained occurrences a route must still offload before a
/// derived request fits its budget at the exact byte length the route sends;
/// zero when the request fits. A route fails with `IMAGE_OFFLOAD_REQUIRED`
/// carrying this count instead of offloading on its own. Source:
/// `content.ts` `requiredImageOffload`.
pub fn required_image_offload(
  messages : Array[RequestMessage],
  budget : LlmImageRequestBudget,
  version_bytes : (ImageBlock) -> Int,
) -> Int {
  let lengths : Array[Int] = []
  for message in messages {
    visit_image_blocks(request_content(message), block => {
      if !block.offloaded {
        let bytes = version_bytes(block)
        let represented = match budget.representation {
          Base64 => base64_length(bytes)
          Raw => bytes
        }
        lengths.push(represented)
      }
    })
  }
  offloaded_image_prefix_count(lengths, budget)
}

///|
/// First eight hex characters of an attachment's `sha256:`-prefixed digest,
/// used by the stable placeholder texts. Source: `content.ts` inline slices.
fn digest_prefix(attachment_id : String) -> String {
  attachment_id[7:15].to_owned()
}

///|
/// Stable identity text for one image reference.
/// Source: `content.ts` `imageIdentity`.
fn image_identity(attachment : ImageAttachmentRef) -> String {
  match attachment.name {
    None => "\{attachment.attachment_id}"
    Some(name) => "\{quote_json(name)} (\{attachment.attachment_id})"
  }
}

///|
/// Deterministic description of the normalized read-only copy and its
/// uncertainty relative to the source. Source: `content.ts`
/// `normalizedAccessText`.
fn normalized_access_text(
  attachment : ImageAttachmentRef,
  access : ImageAttachmentAccess,
) -> String {
  " Normalized copy (read-only; may be resized or re-encoded): \{quote_json(access.readonly_path)} (\{attachment.width}x\{attachment.height}px, \{attachment.media_type})." +
  " Source dimensions, format, and byte size may differ." +
  " Copy to a writable path ending in \{image_attachment_extension(attachment.media_type)} before editing."
}

///|
/// File extension for one image media type. Source: `content.ts`
/// `extension`.
fn image_attachment_extension(media_type : ImageMediaType) -> String {
  match media_type {
    Png => ".png"
    Jpeg => ".jpg"
    Webp => ".webp"
    Gif => ".gif"
  }
}

///|
/// History without developer messages; routes that cannot read tool updates
/// receive none. Source: `content.ts` `withoutDeveloperMessages`.
fn without_developer_messages(
  messages : Array[RequestMessage],
) -> Array[RequestMessage] {
  if !messages.any(message => request_role(message) is Developer) {
    return messages
  }
  messages.filter(message => !(request_role(message) is Developer))
}

///|
/// Index of the declaration named `name`, when present.
fn declaration_index(declarations : Array[ToolSchema], name : String) -> Int? {
  for index, tool in declarations {
    if tool.name == name {
      return Some(index)
    }
  }
  None
}

///|
/// Provider declarations from session-folded history without changing logged
/// active tools. Later additions activate their definitions at their recorded
/// position. Removal blocks disable tools without discarding their historical
/// definitions on in-history routes; addition-only routes must omit inactive
/// tools because they cannot deactivate through history.
/// Source: `content.ts` `toolDeclarations`.
fn tool_declarations(
  tools : Array[ToolSchema],
  mode : ToolUpdate,
  history : ToolHistory,
) -> Array[ToolSchema] {
  let declarations : Array[ToolSchema] = []
  for tool in history.tools {
    declarations.push(tool)
  }
  for update in history.updates {
    for tool in update.additions {
      if declaration_index(declarations, tool.name) is None {
        // Later additions activate these definitions at their recorded position.
        declarations.push({ ..tool, defer_loading: true, })
      }
    }
  }
  match mode {
    ToolUpdate::InHistory => declarations
    ToolUpdate::AdditionOnly =>
      declarations.filter(tool => tools.any(active => active.name == tool.name))
  }
}

///|
/// Construct provider declarations from session-folded history without
/// changing logged active tools. Unsupported routes and incomplete history
/// use current declarations without developer updates. Explicitly deferred
/// baseline tools become available only after their first retained addition.
///
/// - `messages`: complete request inputs, or the prefix selected for an
///   auxiliary call.
/// - `tools`: currently active tool schemas; empty means the request declares
///   no tools.
/// - `tool_update`: the resolved route's update mode; `None` is an
///   unsupported route.
/// - `history`: immutable state folded from committed headers and developer
///   messages.
///
/// Returns provider declarations and the corresponding filtered history.
/// Source: `content.ts` `projectToolUpdates`.
pub fn project_tool_updates(
  messages : Array[RequestMessage],
  tools : Array[ToolSchema],
  tool_update : ToolUpdate?,
  history? : ToolHistory? = None,
) -> ProjectedToolUpdates {
  match tool_update {
    None => {
      // Unsupported routes need immediately available tools and no update messages.
      let immediate = if tools.any(tool => tool.defer_loading) {
        tools.map(tool => { ..tool, defer_loading: false, })
      } else {
        tools
      }
      { messages: without_developer_messages(messages), tools: immediate, }
    }
    Some(mode) =>
      match history {
        None =>
          // Current schemas alone cannot resolve definitions referenced by
          // past updates.
          { messages: without_developer_messages(messages), tools, }
        Some(history) => {
          let developer_ids : Array[MessageId] = []
          for message in messages {
            match message {
              Durable(durable) =>
                if durable.role is Developer {
                  developer_ids.push(durable.id)
                }
              RequestOnlyUser(_) => ()
            }
          }
          if history.updates.any(update => {
              !developer_ids.contains(update.message_id)
            }) {
            // An auxiliary prefix may omit updates needed to activate
            // historical declarations.
            return { messages: without_developer_messages(messages), tools, }
          }
          let declarations = tool_declarations(tools, mode, history)
          let update_ids = history.updates.map(update => update.message_id)
          // Deferred baseline tools still need their first addition to
          // become available.
          let mut offered : Array[String] = []
          for tool in history.tools {
            if !tool.defer_loading {
              offered.push(tool.name)
            }
          }
          let projected : Array[RequestMessage] = []
          let mut changed = false
          for message in messages {
            let durable = match message {
              Durable(durable) => durable
              RequestOnlyUser(_) => {
                projected.push(message)
                continue
              }
            }
            if !(durable.role is Developer) {
              projected.push(message)
              continue
            }
            // Earlier declaration series do not govern the current tool set.
            if !update_ids.contains(durable.id) {
              changed = true
              continue
            }
            let content : Array[ContentBlock] = []
            for block in durable.content {
              match block {
                ToolAddition(name) =>
                  // Only declared tools that are not already available need activation.
                  if declaration_index(declarations, name) is Some(_) &&
                    !offered.contains(name) {
                    offered.push(name)
                    content.push(block)
                  }
                ToolRemoval(name) =>
                  // Addition-only routes cannot deactivate a tool through history.
                  match mode {
                    ToolUpdate::InHistory =>
                      if offered.contains(name) {
                        offered = offered.filter(existing => existing != name)
                        content.push(block)
                      }
                    ToolUpdate::AdditionOnly => ()
                  }
                _ => content.push(block)
              }
            }
            if content.length() == 0 {
              changed = true
              continue
            }
            if content.length() == durable.content.length() {
              projected.push(message)
            } else {
              changed = true
              projected.push(Durable({ ..durable, content, }))
            }
          }
          {
            messages: if changed {
              projected
            } else {
              messages
            },
            tools: declarations,
          }
        }
      }
  }
}
