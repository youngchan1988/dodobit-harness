// Retained request-image references and per-occurrence transport budgets.
// Ported from deepseek-harness `packages/llm/llm/src/request-images.ts` (added
// by the 0.2.3-alpha.2 sync; `requiredImageOffload` moved here from
// `content.ts`, whose re-export has no counterpart in a flat package export).
//
// Deviations from the TS source, kept deliberate:
// - `retainedImageBlocks` is a generator upstream and is materialized here as
//   an array of the dateless `ImageBlock`; the two consumers below read it
//   once each, so no laziness is lost.
// - `requiredImageOffload` and `requestImageBudgetFailure` take the exact
//   request-version byte count as a callback over the occurrence. Upstream
//   first reads `RequestImageAttachment.bytes` out of a prepared-version map
//   keyed by attachment id; the port's typed attachment vocabulary has no
//   prepared-version record (image binary compression is a host concern), and
//   one attachment id always yields one byte count, so the callback carries
//   the same contract.
// - `requestImageBudgetFailure`'s `LlmFailure` is a struct here, so an
//   offload failure returns its optional `offloadImages` count in the same
//   value as its code and message.

///|
/// Base64 length of raw image bytes, including padding.
/// Source: `request-images.ts` `base64Length`.
fn base64_length(bytes : Int) -> Int {
  (bytes + 2) / 3 * 4
}

///|
/// Ceiling division for positive operands.
fn ceil_div(a : Int, b : Int) -> Int {
  (a + b - 1) / b
}

///|
/// Retained image occurrences in wire order, including repeated references.
/// An occurrence the surface already marked offloaded contributes no bytes.
/// Source: `request-images.ts` `retainedImageBlocks`.
fn retained_image_blocks(messages : Array[RequestMessage]) -> Array[ImageBlock] {
  let blocks : Array[ImageBlock] = []
  for message in messages {
    for block in request_content(message) {
      match block {
        Image(image) => if !image.offloaded { blocks.push(image) }
        _ => ()
      }
    }
  }
  blocks
}

///|
/// Collect one reference per retained attachment for request encoding.
///
/// Order follows the message order of each attachment's first retained
/// occurrence; later occurrences of the same attachment id are skipped.
/// Source: `request-images.ts` `uniqueRequestImageRefs`.
pub fn unique_request_image_refs(
  messages : Array[RequestMessage],
) -> Array[ImageAttachmentRef] {
  let refs : Array[ImageAttachmentRef] = []
  for image in retained_image_blocks(messages) {
    let mut seen = false
    for existing in refs {
      if existing.attachment_id == image.attachment.attachment_id {
        seen = true
        break
      }
    }
    if !seen {
      refs.push(image.attachment)
    }
  }
  refs
}

///|
/// Number of oldest retained image occurrences one route budget removes, in
/// whole count and byte quanta, once the budget is exceeded. The result
/// depends only on the represented lengths, so every route names the count
/// the same way. Source: `request-images.ts` `offloadedImagePrefixCount`.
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
/// Represented length of every retained occurrence, oldest first, at the
/// exact byte length the route sends: raw bytes, or their base64 encoding for
/// inline transport.
fn represented_lengths(
  messages : Array[RequestMessage],
  representation : ImageRepresentation,
  version_bytes : (ImageBlock) -> Int,
) -> Array[Int] {
  let lengths : Array[Int] = []
  for image in retained_image_blocks(messages) {
    let bytes = version_bytes(image)
    lengths.push(
      match representation {
        Base64 => base64_length(bytes)
        Raw => bytes
      },
    )
  }
  lengths
}

///|
/// Number of oldest retained occurrences a route must still offload before a
/// derived request fits its budget at the exact byte length the route sends;
/// zero when the request fits. A route fails with `IMAGE_OFFLOAD_REQUIRED`
/// carrying this count instead of offloading on its own.
/// Source: `request-images.ts` `requiredImageOffload`.
pub fn required_image_offload(
  messages : Array[RequestMessage],
  budget : LlmImageRequestBudget,
  version_bytes : (ImageBlock) -> Int,
) -> Int {
  let lengths = represented_lengths(
    messages,
    budget.representation,
    version_bytes,
  )
  offloaded_image_prefix_count(lengths, budget)
}

///|
/// Check every retained occurrence against the budget of the selected wire
/// representation.
///
/// Returns the structured offload failure carrying how many more of the
/// oldest retained occurrences must be offloaded, or `None` when the retained
/// images fit. `overflow_message` is the adapter diagnostic identifying the
/// exceeded budget.
/// Source: `request-images.ts` `requestImageBudgetFailure`.
pub fn request_image_budget_failure(
  messages : Array[RequestMessage],
  budget : LlmImageRequestBudget,
  version_bytes : (ImageBlock) -> Int,
  overflow_message : String,
) -> LlmFailure? {
  let offload_images = required_image_offload(messages, budget, version_bytes)
  if offload_images == 0 {
    return None
  }
  Some({
    message: "\{overflow_message}; \{offload_images} more oldest occurrence(s) must be offloaded.",
    code: IMAGE_OFFLOAD_REQUIRED_CODE,
    status: None,
    provider_retry_after_ms: None,
    request_id: None,
    offload_images: Some(offload_images),
  })
}
