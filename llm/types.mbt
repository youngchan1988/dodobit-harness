// Provider-neutral message and streaming vocabulary.
// Ported from deepseek-harness `packages/llm/llm/src/types.ts`,
// `packages/attachment/attachment/src/types.ts` (refs only), and
// `packages/llm/llm/src/brand.ts` (brands erased: ids are plain `String`).
//
// Semantic differences from the TS sources are noted at each block.
//
// Deviations introduced by the 0.2.1-rc.2 sync, all deliberate:
// - `ToolResultBlock` is gone: a tool result is now a first-class `Tool`-role
//   `Message` (`message.mbt`), and tool *changes* ride developer messages as
//   `ToolAddition(String)` / `ToolRemoval(String)` content blocks. Upstream's
//   `tool?: never` reserved field has no value-level counterpart; the port
//   carries the tool name directly, per the sync contract.
// - `RequestMessage` closes TS's `Message | RequestUserInput` union as an
//   enum: `Durable(Message)` for log-derived messages, `RequestOnlyUser` for
//   identity-free one-shot user inputs.
// - `ProjectedToolUpdates.tools` is a plain array; upstream's `undefined`
//   ("keep the caller's declarations") becomes an empty array ("no
//   declarations"), per the sync contract. `project_tool_updates` always
//   returns concrete declarations, so no reference-identity escape hatch is
//   needed.
// - TS interface inheritance (`LlmResolvedModelInfo extends LlmModelInfo`,
//   `LlmCallConfig extends LlmCallControls`) becomes repeated fields; MoonBit
//   structs do not inherit.
// - `ToolSchema.defer_loading` is a `Bool` (default `false`); upstream types
//   it `true`-only (`deferLoading?: true`).
// - `GenerateOptions.signal` (an `AbortSignal`) is not portable; the port's
//   seam carries cancellation outside the request value. `sessionId`'s
//   cordis brand is a plain `String?` here.
// - By the 0.2.3-alpha.2 sync: `LlmModelBadge`/`LlmModelInfo.badge` and the
//   `llm/models-updated` hook are model-catalog presentation metadata for
//   the unported selectors, and `LlmRequestPurposeMap` is TS declaration
//   merging over a caller-extensible string union — the port keeps the closed
//   `RequestPurpose` enum the typed seam already publishes.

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
/// Input dimensions after EXIF orientation and before normalization scaling.
/// Source: `packages/attachment/attachment/src/types.ts:25`
/// `originalDimensions`.
pub(all) struct AttachmentDimensions {
  width : Int
  height : Int
} derive(Eq, Debug)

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
  /// Present only when normalization reduced the image.
  original_dimensions : AttachmentDimensions?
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
/// Activates a tool definition from a developer event's referenced request
/// header. Carries exactly one tool name; the historical request header owns
/// the schema (upstream reserves an inline `tool?: never` definition against
/// misuse, which has no value-level counterpart here).
/// Source: `types.ts` `ToolAdditionBlock`.
pub(all) struct ToolAdditionBlock {
  /// Name of exactly one tool in the referenced historical header.
  tool_name : String
} derive(Eq, Debug)

///|
/// Records the dynamic removal of a tool identified by its session-local
/// name. Source: `types.ts` `ToolRemovalBlock`.
pub(all) struct ToolRemovalBlock {
  tool_name : String
} derive(Eq, Debug)

///|
/// Any known content block. TS keys these by a merge-extensible `type` map
/// (`ContentBlockMap`); MoonBit closes the union as one enum, so unknown
/// plugin block kinds have no representation yet (open question in the port
/// plan). Tool-change blocks belong to developer messages;
/// `project_tool_updates` selects what each route receives.
/// Source: `types.ts` `ContentBlock`.
pub(all) enum ContentBlock {
  Text(TextBlock)
  Reasoning(ReasoningBlock)
  Image(ImageBlock)
  File(FileBlock)
  ToolCall(ToolCallBlock)
  /// Activates one historically declared tool; the payload is the tool name.
  ToolAddition(String)
  /// Removes one active tool; the payload is the tool name.
  ToolRemoval(String)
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
  ToolAdditionT
  ToolRemovalT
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
  /// Requests deferred loading of the tool definition into model context,
  /// independently of whether a tool-addition block records the tool.
  /// Uses Anthropic's defer_loading terminology. Upstream types the field
  /// `deferLoading?: true`; a `Bool` carries the same two states (`false`
  /// is the omitted field) without a second absent/true split.
  defer_loading : Bool
  name : String
  description : String
  /// JSON Schema object for the arguments.
  parameters : Json
} derive(Eq, Debug)

///|
/// Declared mid-conversation system prompt handling of one resolved route.
/// `None` at a use site means the route reads only a leading system message.
///
/// `InHistory` says whether the route accepts native system updates within
/// conversation history; it does not select system-section admission.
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

///|
/// How a model accepts native tool declarations that change mid-conversation.
/// `AdditionOnly`: the model reads a `tool-addition` block in a later
/// developer message as activating a tool declared with `defer_loading`, so
/// an added tool follows the cached history instead of rewriting the
/// declaration list. `InHistory`: the model additionally reads `tool-removal`
/// blocks, so a removed tool keeps its declaration and the removal follows
/// the history. Absent (`None` at a use site) means every request declares
/// the complete current tool list. Source: `types.ts` `ToolUpdate`.
pub(all) enum ToolUpdate {
  InHistory
  AdditionOnly
} derive(Eq, Debug)

///|
/// One developer message's tool changes, with added definitions resolved
/// from the event's referenced request header.
/// Source: `types.ts` `ToolHistory.updates` member.
pub(all) struct ToolHistoryUpdate {
  /// Identity used to locate this update in the derived request history.
  message_id : MessageId
  /// Added definitions resolved from the event's referenced request header.
  additions : Array[ToolSchema]
} derive(Eq, Debug)

///|
/// Logged tool declarations and update identities since the last declaration
/// reset. Source: `types.ts` `ToolHistory`.
pub(all) struct ToolHistory {
  /// Complete active declarations at the start of this history.
  tools : Array[ToolSchema]
  /// Ordered developer messages, with additions resolved from their
  /// historical headers.
  updates : Array[ToolHistoryUpdate]
} derive(Eq, Debug)

///|
/// A durable conversation message or a user input used only for one request.
/// Upstream's `RequestUserInput` is an identity-free, source-free user-role
/// value; the port closes the union as an enum variant carrying its content.
/// Source: `types.ts` `RequestMessage` / `RequestUserInput`.
pub(all) enum RequestMessage {
  Durable(Message)
  /// Identity-free user input for one request; no durable Session identity
  /// or source.
  RequestOnlyUser(Array[ContentBlock])
} derive(Eq, Debug)

///|
/// Request messages and tools after one route's tool update projection.
/// Source: `content.ts` `ProjectedToolUpdates`.
///
/// Upstream types `tools` `readonly ToolSchema[] | undefined`, where
/// `undefined` tells the caller to keep its own declarations; the port's
/// empty array means "no declarations" (sync contract), and
/// `project_tool_updates` always returns the concrete declaration list.
pub(all) struct ProjectedToolUpdates {
  /// History with only the developer updates supported by this route and
  /// declaration series.
  messages : Array[RequestMessage]
  /// Provider declarations, including deferred and retained definitions when
  /// supported; empty when the route receives no declarations.
  tools : Array[ToolSchema]
} derive(Eq, Debug)

///|
/// Merge-extensible provider model modality vocabulary, closed here. The
/// variants carry a `Modality` prefix because bare `Text`/`Image` would clash
/// with the `ContentBlock` constructors in this package.
/// Source: `types.ts` `ModelModality`.
pub(all) enum ModelModality {
  ModalityText
  ModalityImage
} derive(Eq, Debug)

///|
/// One adapter-discovered model; catalog membership is advisory, not request
/// validation. Source: `types.ts` `LlmModelInfo`.
pub(all) struct LlmModelInfo {
  /// Provider route that owns this model entry.
  provider : String
  /// Model id passed to `GenerateOptions.model`.
  id : String
  /// Human-readable model name for selectors.
  name : String
  /// Optional user-facing distinction from otherwise similar models.
  description : String?
  /// Accepted request modalities; absent means unknown, while an explicit
  /// omission is negative capability.
  input_modalities : Array[ModelModality]?
} derive(Eq, Debug)

///|
/// Provider-owned context capacity for one exact provider/model route.
/// Source: `types.ts` `LlmModelContext`.
pub(all) struct LlmModelContext {
  /// Maximum combined request and response context in tokens.
  context_window : Int
} derive(Eq, Debug)

///|
/// Display metadata for one adapter-owned reasoning effort.
/// Source: `types.ts` `LlmReasoningEffortInfo`.
pub(all) struct LlmReasoningEffortInfo {
  /// Opaque stable value accepted by `GenerateOptions.reasoning_effort`.
  id : ReasoningEffortId
  /// Human-readable effort name for selectors and diagnostics.
  name : String
  /// Optional user-facing distinction from otherwise similar efforts.
  description : String?
} derive(Eq, Debug)

///|
/// Selectable reasoning efforts for one exact provider/model route.
/// Source: `types.ts` `LlmModelReasoningInfo`.
pub(all) struct LlmModelReasoningInfo {
  /// Supported efforts from least to greatest selectable reasoning effort,
  /// not predicted token use or latency.
  efforts : Array[LlmReasoningEffortInfo]
  /// Adapter-configured default materialized into requests when callers omit
  /// an effort. Absence preserves the provider's own default.
  default_effort : ReasoningEffortId?
} derive(Eq, Debug)

///|
/// Exact-route model metadata resolved by its owning adapter. TS declares
/// `extends LlmModelInfo`; the port repeats those fields (no inheritance).
/// Source: `types.ts` `LlmResolvedModelInfo`.
pub(all) struct LlmResolvedModelInfo {
  /// Provider route that owns this model entry.
  provider : String
  /// Model id passed to `GenerateOptions.model`.
  id : String
  /// Human-readable model name for selectors.
  name : String
  /// Optional user-facing distinction from otherwise similar models.
  description : String?
  /// Accepted request modalities; absent means unknown.
  input_modalities : Array[ModelModality]?
  /// Provider-owned context capacity when known.
  context : LlmModelContext?
  /// Adapter-configured per-request output cap materialized when callers
  /// omit one.
  default_max_tokens : Int?
  /// Adapter-owned selectable reasoning levels when exposed.
  reasoning : LlmModelReasoningInfo?
  /// Declared mid-conversation system prompt handling; absent means only a
  /// leading system message is read.
  system_prompt_update : SystemPromptUpdate?
  /// Declared mid-conversation tool declaration handling; absent means every
  /// request declares the complete tool list.
  tool_update : ToolUpdate?
} derive(Eq, Debug)

///|
/// Authentication a provider route performs without a credential reference
/// in its profile. Source: `types.ts` `LlmNativeAuth`.
pub(all) struct LlmNativeAuth {
  /// Environment variables the route's authentication reads, in lookup
  /// order; empty when it reads none.
  env : Array[String]
  /// Whether a stored OAuth sign-in can authenticate the route.
  oauth : Bool
} derive(Eq, Debug)

///|
/// One provider route an adapter plugin can activate through configuration,
/// whether or not the route is currently registered. Source: `types.ts`
/// `LlmConfigurableProvider`.
pub(all) struct LlmConfigurableProvider {
  /// Provider route key this entry activates when configured.
  provider : String
  /// Human-readable provider name for configuration surfaces.
  display_name : String
  /// User-settings namespace whose section configures this provider.
  settings_ns : String
  /// Path from that namespace's section root to this provider's profile
  /// object; empty when the whole section is the profile.
  settings_path : Array[String]
  /// Whether the owning adapter knows this route only because configuration
  /// declared it. Absent means the adapter draws no such distinction.
  declared : Bool?
  /// Route endpoint the adapter uses when the profile sets no `baseURL`; the
  /// adapter may still send an individual model to that model's own endpoint.
  /// Absent when the route has no fixed endpoint.
  default_base_url : String?
  /// Environment variables used to construct a provider endpoint; absent
  /// when none are reported.
  base_url_env : Array[String]?
  /// Authentication the adapter performs when the profile names no
  /// credential reference; absent when it reports none.
  native_auth : LlmNativeAuth?
  /// Configuration diagnostic for repair; unaffected models may remain
  /// serviceable.
  error : String?
} derive(Eq, Debug)

///|
/// Provider-neutral classification for an auxiliary model call. Ordinary
/// conversation requests leave it unset. Source: `types.ts`
/// `GenerateOptions.purpose`.
pub(all) enum RequestPurpose {
  Compaction
  SessionTitle
} derive(Eq, Debug)

///|
/// A single model request, fully assembled. Source: `types.ts`
/// `GenerateOptions`.
///
/// Deviations: `signal` (a JS `AbortSignal`) has no portable value
/// representation; the port's host seam carries cancellation outside the
/// request. `sessionId`'s cordis brand is a plain optional string.
pub(all) struct GenerateOptions {
  /// Registered provider route selecting the adapter instance.
  provider : String
  model : String
  /// Adapter-owned reasoning effort selected for this exact model.
  reasoning_effort : ReasoningEffortId?
  /// Ordered conversation messages, exactly as the provider sees them. A
  /// loop-built request passes the derived history, whose leading system-role
  /// message carries the system prompt; a hand-built one-shot may include
  /// identity-free user inputs.
  messages : Array[RequestMessage]
  /// System prompt text for one-shot callers; adapters map it to the
  /// provider's system slot ahead of `messages`. Loop-built requests leave
  /// it undefined.
  system : String?
  /// Tool schemas (adapters map to the provider's `tools` field).
  tools : Array[ToolSchema]?
  /// Session-folded tool history used for route projection; omission sends
  /// complete declarations without tool updates.
  tool_history : ToolHistory?
  temperature : Double?
  max_tokens : Int?
  /// Stop sequences: generation halts as soon as the model produces any one
  /// of these strings. The stop string itself is not included in the output.
  stop : Array[String]?
  /// Session identity stamped by the loop for request routing.
  session_id : String?
  /// Provider-neutral classification for an auxiliary model call.
  purpose : RequestPurpose?
} derive(Eq, Debug)
