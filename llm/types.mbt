// Provider-neutral message and streaming vocabulary.
// Ported from deepseek-harness `packages/llm/llm/src/types.ts`,
// `packages/attachment/attachment/src/types.ts` (refs only), and
// `packages/llm/llm/src/brand.ts` (brands erased: ids are plain `String`).
//
// Semantic differences from the TS sources are noted at each block.

///|
/// Raster image formats accepted by the version-one attachment path.
/// Source: `packages/attachment/attachment/src/types.ts` `ImageMediaType`.
pub(all) enum ImageMediaType {
  Png
  Jpeg
  Webp
  Gif
} derive(Eq, Debug)

///|
impl Show for ImageMediaType with fn output(self, logger) {
  logger.write_string(image_media_type_name(self))
}

///|
/// Durable, serializable reference to one immutable normalized image.
/// `attachment_id` is an opaque storage identifier: never a filesystem path
/// or bearer URL. Source: `packages/attachment` `ImageAttachmentRef`.
pub(all) struct ImageAttachmentRef {
  attachment_id : String
  media_type : ImageMediaType
  /// Exact encoded byte length.
  bytes : Int
  /// Intrinsic encoded width in pixels.
  width : Int
  /// Intrinsic encoded height in pixels.
  height : Int
  /// Optional display name stripped of local path information.
  name : String?
} derive(Eq, Debug)

///|
/// Durable, serializable reference to one verbatim stored file, whose
/// `attachment_id` is the content digest of exactly those bytes.
/// Source: `packages/attachment` `FileAttachmentRef`.
pub(all) struct FileAttachmentRef {
  attachment_id : String
  name : String
  bytes : Int
} derive(Eq, Debug)

// `MessageId` and `ToolCallId` are owned by `brand.mbt`, which ports
// `packages/llm/llm/src/brand.ts`; the TS sources declare them there too.

///|
/// Plain text visible to the end user.
/// Source: `types.ts` `TextBlock`.
pub(all) struct TextBlock {
  text : String
} derive(Eq, Debug)

///|
/// Reasoning / thinking content, distinct from visible text.
/// Source: `types.ts` `ReasoningBlock`.
pub(all) struct ReasoningBlock {
  text : String
} derive(Eq, Debug)

///|
/// A durable raster image reference, valid in user or assistant content.
/// `offloaded` records a durable image-offload decision or a preserved
/// message rewrite: every route sends placeholder text naming the image and
/// its available read-only path instead of image bytes.
/// Source: `types.ts` `ImageBlock`.
pub(all) struct ImageBlock {
  attachment : ImageAttachmentRef
  offloaded : Bool
} derive(Eq, Debug)

///|
/// A durable verbatim file reference, valid in user content. Files never
/// reach a provider natively: request assembly projects every occurrence to
/// deterministic handle text while the durable log keeps the structured
/// reference. Source: `types.ts` `FileBlock`.
pub(all) struct FileBlock {
  attachment : FileAttachmentRef
} derive(Eq, Debug)

///|
/// A tool invocation requested by the model. `arguments` is the raw JSON
/// string as produced by the model. Source: `types.ts` `ToolCallBlock`.
pub(all) struct ToolCallBlock {
  id : ToolCallId
  name : String
  arguments : String
} derive(Eq, Debug)

///|
/// The result of a tool invocation, sent back to the model.
/// Source: `types.ts` `ToolResultBlock`.
pub(all) struct ToolResultBlock {
  tool_call_id : ToolCallId
  content : Array[ContentBlock]
  is_error : Bool
} derive(Eq, Debug)

///|
/// Any known content block. TS keys these by a merge-extensible `type` map
/// (`ContentBlockMap`); MoonBit closes the union as one enum, so unknown
/// plugin block kinds have no representation yet (open question in the port
/// plan). Source: `types.ts` `ContentBlock`.
pub(all) enum ContentBlock {
  Text(TextBlock)
  Reasoning(ReasoningBlock)
  Image(ImageBlock)
  File(FileBlock)
  ToolCall(ToolCallBlock)
  ToolResult(ToolResultBlock)
} derive(Eq, Debug)

///|
/// The block `type` tag vocabulary, kept for raw stream chunk framing
/// (`block-start` names the block kind before its payload exists).
pub(all) enum BlockType {
  TextT
  ReasoningT
  ImageT
  FileT
  ToolCallT
  ToolResultT
} derive(Eq, Debug)

///|
/// Serializable provider or transport failure facts; policy decides whether
/// they are retryable. Source: `types.ts` `LlmFailure`.
pub(all) struct LlmFailure {
  /// Human-readable provider or transport failure.
  message : String
  /// Stable provider-neutral machine-routing code.
  code : String
  /// HTTP status returned by the provider, when available.
  status : Int?
  /// Provider-requested delay in milliseconds, when valid and available.
  provider_retry_after_ms : Int?
  /// Opaque provider-issued request identifier for diagnostics.
  request_id : String?
  /// With code `IMAGE_OFFLOAD_REQUIRED`: how many more of the oldest
  /// retained image occurrences the route needs offloaded before the same
  /// request fits its exact byte accounting.
  offload_images : Int?
} derive(Eq, Debug)

///|
/// Why a model response stopped. TS keeps this merge-extensible via
/// `FinishReasonMap`; the core vocabulary is closed here.
pub(all) enum FinishReason {
  Stop
  ToolCalls
  MaxTokens
  Aborted(LlmFailure)
  Error(LlmFailure)
} derive(Eq, Debug)

///|
/// Token accounting for one model call. Counts are DISJOINT: `input_tokens`
/// is uncached input only; cached input is reported separately as
/// `cache_read_tokens`/`cache_write_tokens` (billed input = sum of the
/// three). Source: `types.ts` `TokenUsage`.
pub(all) struct TokenUsage {
  input_tokens : Int
  output_tokens : Int
  /// Exact full-call total; omitted when unavailable or inconsistent.
  total_tokens : Int?
  cache_read_tokens : Int?
  cache_write_tokens : Int?
  reasoning_tokens : Int?
} derive(Eq, Debug)

///|
/// Whether a route accounts raw file bytes or inline base64 length.
/// Source: `types.ts` `LlmImageRequestBudget.representation`.
pub(all) enum ImageRepresentation {
  Raw
  Base64
} derive(Eq, Debug)

///|
/// Request-image budget one exact image-capable route enforces over the
/// retained occurrences' exact request-version bytes; for the `Base64`
/// representation each byte count expands to its encoded length.
/// Source: `types.ts` `LlmImageRequestBudget`.
pub(all) struct LlmImageRequestBudget {
  representation : ImageRepresentation
  /// Accumulated represented image bytes the route accepts; absent leaves
  /// bytes unbounded.
  max_bytes : Int?
  /// Image occurrences the route accepts; absent leaves the count unbounded.
  max_images : Int?
  /// Represented bytes removed as one deterministic advance step; absent
  /// removes the minimum.
  byte_quantum : Int?
  /// Occurrences removed as one deterministic advance step; absent removes
  /// the minimum.
  count_quantum : Int?
} derive(Eq, Debug)

///|
/// Adapter-private lossless-JSON state for replaying a successful response,
/// carried by a terminal `finish` chunk and stored on the assembled
/// assistant message's model source. Both halves stay opaque to the harness.
/// TS types both halves `unknown`; here they are lossless-JSON text.
pub(all) struct ReplayEnvelope {
  /// Response-level adapter-private metadata (ids, native stop reason).
  response : String
  /// Per-block metadata, one entry per emitted block in first-seen stream
  /// order. When assembly drops a block it drops the entry at the same
  /// position; a length mismatch discards the whole envelope.
  blocks : Array[String]?
} derive(Eq, Debug)

///|
/// Raw streaming protocol emitted by adapters. Block indexes correlate
/// interleaved deltas, and `BlockEnd` carries the assembled block. Adapters
/// emit usage before the terminal finish and nothing afterward; tool
/// arguments remain raw JSON strings. Source: `types.ts` `StreamChunk`.
pub(all) enum StreamChunk {
  BlockStart(Int, BlockType)
  TextDelta(Int, String)
  ReasoningDelta(Int, String)
  ToolCallDelta(Int, ToolCallId, String?, String)
  BlockEnd(Int, ContentBlock)
  Usage(TokenUsage)
  Finish(FinishReason, ReplayEnvelope?)
} derive(Eq, Debug)

///|
/// JSON-schema description of a tool, as sent to the model. TS types
/// `parameters` as `Record<string, unknown>`; here it is a JSON value.
/// Source: `types.ts` `ToolSchema`.
pub(all) struct ToolSchema {
  name : String
  description : String
  /// JSON Schema object for the arguments.
  parameters : Json
}

///|
/// Declared mid-conversation system prompt handling of one resolved route.
/// `None` at a use site means the route reads only a leading system message.
///
/// Source: `packages/llm/llm/src/types.ts:383` `SystemPromptUpdate` — a
/// one-value string-literal union in TS, an enum here so a later value is an
/// added variant rather than a new string every reader must know. Added by the
/// session stage: `core/session/src/types.ts:250` names it in its
/// `RequestContext`, which the base-types stage did not need yet.
pub(all) enum SystemPromptUpdate {
  /// The route reads the latest `system` message at any position as the
  /// effective system prompt.
  InHistory
} derive(Eq, Debug)

///|
/// Render one image media type in its canonical MIME form, matching the TS
/// string-literal union values.
pub fn image_media_type_name(media_type : ImageMediaType) -> String {
  match media_type {
    Png => "image/png"
    Jpeg => "image/jpeg"
    Webp => "image/webp"
    Gif => "image/gif"
  }
}
