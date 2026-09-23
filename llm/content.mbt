// Content-block structure helpers: image/file detection, deterministic
// model-facing handle texts, and request projections.
// Ported from deepseek-harness `packages/llm/llm/src/content.ts` (pure
// functions only; `resolveImageAttachmentAccess` stays out — it needs the
// attachment-store and filesystem-provider seams, a later unit).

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
/// True when typed model content contains an image block, walking nested
/// tool-result content. This is the one recursive image walk shared by every
/// image policy, so a consumer cannot silently diverge on nesting depth.
/// Source: `content.ts` `contentHasImage`.
pub fn content_has_image(content : Array[ContentBlock]) -> Bool {
  for block in content {
    match block {
      Image(_) => return true
      ToolResult(result) => if content_has_image(result.content) { return true }
      _ => ()
    }
  }
  false
}

///|
/// True when typed model content contains a file block, walking nested
/// tool-result content on the same recursion every file policy shares.
/// Source: `content.ts` `contentHasFile`.
pub fn content_has_file(content : Array[ContentBlock]) -> Bool {
  for block in content {
    match block {
      File(_) => return true
      ToolResult(result) => if content_has_file(result.content) { return true }
      _ => ()
    }
  }
  false
}

///|
/// Visit every image occurrence of typed content in message order, including
/// nested tool-result content. Source: `content.ts` `visitImageBlocks`.
fn visit_image_blocks(
  content : Array[ContentBlock],
  visit : (ImageBlock) -> Unit,
) -> Unit {
  for block in content {
    match block {
      Image(image) => visit(image)
      ToolResult(result) => visit_image_blocks(result.content, visit)
      _ => ()
    }
  }
}

///|
/// Replace every file occurrence, including nested tool results, with handle
/// text. Returns the input list unchanged when nothing differs.
/// Source: `content.ts` `replaceFilesWithHandles`.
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
      ToolResult(result) => {
        let content = replace_files_with_handles(result.content, resolve_path)
        if content != result.content {
          if next is None {
            next = Some(prefix(blocks, index))
          }
          next.unwrap().push(ToolResult({ ..result, content, }))
        } else if next is Some(list) {
          list.push(block)
        }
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
/// Project durable file history into deterministic handle text for every
/// model route. Unlike images, no provider receives file blocks natively, so
/// this projection is unconditional in request assembly. Source:
/// `content.ts` `projectFilesToText`.
pub fn project_files_to_text(
  messages : Array[Message],
  resolve_path : (FileAttachmentRef) -> String?,
) -> Array[Message] {
  if !messages.any(m => content_has_file(m.content)) {
    return messages
  }
  messages.map(message => {
    let content = replace_files_with_handles(message.content, resolve_path)
    { ..message, content, }
  })
}

///|
/// Replace every offloaded occurrence, including nested tool results, with
/// its placeholder. Source: `content.ts` `replaceOffloadedImages`.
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
      ToolResult(result) => {
        let content = replace_offloaded_images(result.content, placeholder)
        if content != result.content {
          if next is None {
            next = Some(prefix(blocks, index))
          }
          next.unwrap().push(ToolResult({ ..result, content, }))
        } else if next is Some(list) {
          list.push(block)
        }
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
  messages : Array[Message],
  placeholder : (ImageAttachmentRef) -> String,
) -> Array[Message] {
  messages.map(message => {
    let content = replace_offloaded_images(message.content, placeholder)
    { ..message, content, }
  })
}

///|
/// Replace every image occurrence, including nested tool results, with its
/// text-only placeholder. Source: `content.ts` `replaceImagesForTextModel`.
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
      ToolResult(result) => {
        let content = replace_images_for_text_model(result.content)
        if content != result.content {
          if next is None {
            next = Some(prefix(blocks, index))
          }
          next.unwrap().push(ToolResult({ ..result, content, }))
        } else if next is Some(list) {
          list.push(block)
        }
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
/// Project durable image history into deterministic text for an exact
/// text-only model. Source: `content.ts` `projectImagesForTextModel`.
pub fn project_images_for_text_model(
  messages : Array[Message],
) -> Array[Message] {
  if !messages.any(m => content_has_image(m.content)) {
    return messages
  }
  messages.map(message => {
    let content = replace_images_for_text_model(message.content)
    { ..message, content, }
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
  messages : Array[Message],
  budget : LlmImageRequestBudget,
  version_bytes : (ImageBlock) -> Int,
) -> Int {
  let lengths : Array[Int] = []
  for message in messages {
    visit_image_blocks(message.content, block => {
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
