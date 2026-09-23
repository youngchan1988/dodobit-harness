// dsh-llm's owned branded ids: tool-call correlation and provider request
// diagnostics.
//
// Ported from deepseek-harness `packages/llm/llm/src/brand.ts` (76 lines).
// The `Branded<B>` primitive and the stateless constructor live in
// `util/brand.mbt` (`@dsh-brand` there), so every owner of a cross-boundary id
// can brand it without depending on this package.

///|
/// Stable identity carried by one message across inbox, log, and model-request
/// boundaries. Source: `brand.ts:16` `MessageId`.
pub(all) enum MessageIdTag {
  MessageIdTag
} derive(Eq, Debug)

///|
/// The `MessageId` brand. Source: `brand.ts:16`.
pub type MessageId = @util.Branded[MessageIdTag]

///|
/// Brand a message identifier.
/// Source: `brand.ts:23` `MessageId`.
pub fn message_id(id : String) -> MessageId {
  @util.brand_string(id, MessageIdTag)
}

///|
/// Correlates a model-issued tool call with its result. Provider-issued for
/// real adapters; synthesized by mocks and assembler fallbacks.
/// Source: `brand.ts:31` `ToolCallId`.
pub(all) enum ToolCallIdTag {
  ToolCallIdTag
} derive(Eq, Debug)

///|
/// The `ToolCallId` brand. Source: `brand.ts:31`.
pub type ToolCallId = @util.Branded[ToolCallIdTag]

///|
/// Brand a string as a tool-call id.
/// Source: `brand.ts:38` `ToolCallId`.
pub fn tool_call_id(id : String) -> ToolCallId {
  @util.brand_string(id, ToolCallIdTag)
}

///|
/// Provider-issued request identifier retained for diagnostics across package
/// boundaries. Source: `brand.ts:43` `ProviderRequestId`.
pub(all) enum ProviderRequestIdTag {
  ProviderRequestIdTag
} derive(Eq, Debug)

///|
/// The `ProviderRequestId` brand. Source: `brand.ts:43`.
pub type ProviderRequestId = @util.Branded[ProviderRequestIdTag]

///|
/// Brand a provider-issued request identifier; no validation is performed.
/// Source: `brand.ts:50` `ProviderRequestId`.
pub fn provider_request_id(id : String) -> ProviderRequestId {
  @util.brand_string(id, ProviderRequestIdTag)
}

///|
/// Identity of one model streaming attempt, unique within one Agent lifecycle.
/// Source: `brand.ts:55` `LlmAttemptId`.
pub(all) enum LlmAttemptIdTag {
  LlmAttemptIdTag
} derive(Eq, Debug)

///|
/// The `LlmAttemptId` brand. Source: `brand.ts:55`.
pub type LlmAttemptId = @util.Branded[LlmAttemptIdTag]

///|
/// Brand one loop-owned streaming attempt identifier.
/// Source: `brand.ts:62` `LlmAttemptId`.
pub fn llm_attempt_id(id : String) -> LlmAttemptId {
  @util.brand_string(id, LlmAttemptIdTag)
}

///|
/// Adapter-owned identifier for one model's selectable reasoning effort.
/// Source: `brand.ts:67` `ReasoningEffortId`.
pub(all) enum ReasoningEffortIdTag {
  ReasoningEffortIdTag
} derive(Eq, Debug)

///|
/// The `ReasoningEffortId` brand. Source: `brand.ts:67`.
pub type ReasoningEffortId = @util.Branded[ReasoningEffortIdTag]

///|
/// Brand an adapter-owned reasoning-effort identifier; no validation is
/// performed. Source: `brand.ts:74` `ReasoningEffortId`.
pub fn reasoning_effort_id(id : String) -> ReasoningEffortId {
  @util.brand_string(id, ReasoningEffortIdTag)
}
