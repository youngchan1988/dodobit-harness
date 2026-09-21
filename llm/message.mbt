// Message value types and immutable construction helpers.
// Ported from deepseek-harness `packages/llm/llm/src/message.ts`.
//
// Deviations from the TS source, kept deliberate:
// - Branded ids (`MessageId`, `ToolCallId`) are plain `String`.
// - `deepFreeze`/`structuredClone` have no MoonBit equivalent; structs here
//   are immutably shaped (no `mut` fields) and constructors never share the
//   caller's content array — they copy it.
// - Identity is caller-supplied (`id~`); the TS sources mint a random UUID
//   inside `createMessage`. A later util package will own UUID generation.

///|
/// The provider-neutral conversation role of one message.
pub(all) enum Role {
  System
  User
  Assistant
} derive(Eq, Debug)

///|
/// One named contribution to a `Snapshot`-form context, in assembly order.
/// Source: `message.ts` `ContextSnapshotSection`.
pub(all) struct ContextSnapshotSection {
  /// The contributing subsystem's name.
  name : String
  /// That contribution's model-facing text, exactly as assembled.
  text : String
} derive(Eq, Debug)

///|
/// Producer-declared context form and the fields that form requires.
///
/// `MessageSource.kind` answers *who produced this*; the form answers *what
/// kind of thing it is*, and the two axes are deliberately independent. The
/// vocabulary is SEMANTIC, never visual. `Undeclared` is the TS case where
/// `form` is omitted — an undeclared context is the documented default.
/// Source: `message.ts` `ContextForm` + `ContextFormed`.
pub(all) enum ContextForm {
  /// No form declared; presented as opaque content.
  Undeclared
  /// Instructions read out of workspace files the model is expected to follow.
  Instructions
  /// A catalog of items available in this session, republished as it changes.
  Catalog
  /// Current state; a later snapshot from the same producer supersedes an
  /// earlier one. Carries the named contributions in assembly order.
  Snapshot(Array[ContextSnapshotSection])
  /// A one-off account of something that just happened; it supersedes
  /// nothing. Carries the one-line summary.
  Notice(String)
  /// A message another agent addressed to this one.
  Relay
  /// Material lifted out of another session's log, possibly reduced on the
  /// way in.
  Recall
} derive(Eq, Debug)

///|
/// Where a message (or injected content) came from. TS keeps this
/// merge-extensible via `MessageSourceMap` (plugins add their own kinds);
/// the core vocabulary is closed here.
/// Source: `message.ts` `MessageSource`.
pub(all) enum MessageSource {
  User
  /// Contributor plugin and its declared context form.
  Plugin(String, ContextForm)
  /// Provider route and model id that produced the message, plus the
  /// lossless-JSON adapter replay state (opaque; empty string means absent).
  Model(String, String, String?)
  /// The `ToolCallId` whose result this user-role message carries.
  Tool(ToolCallId)
} derive(Eq, Debug)

///|
/// One immutable message representation shared by delivery, durable history,
/// and model requests. Source: `message.ts` `Message`.
pub(all) struct Message {
  /// Stable identity preserved across every representation boundary.
  id : MessageId
  /// Provider-neutral conversation role.
  role : Role
  /// Exact model-facing blocks.
  content : Array[ContentBlock]
  /// Required source fields supplied by the producer.
  source : MessageSource
} derive(Eq, Debug)

///|
/// Bound for a `Notice` summary. The account rides a collapsed transcript
/// row and is committed to the durable log. Source: `message.ts`
/// `CONTEXT_SUMMARY_MAX_CHARS`.
pub const CONTEXT_SUMMARY_MAX_CHARS : Int = 120

///|
/// Bound one `Notice` summary to `CONTEXT_SUMMARY_MAX_CHARS`, ellipsizing
/// with a trailing U+2026 when it exceeds the bound. TS slices by UTF-16
/// code units; MoonBit string indexing is also UTF-16 code units, so the
/// behavior matches, including splitting a surrogate pair at the boundary.
pub fn bound_context_summary(summary : String) -> String {
  if summary.length() <= CONTEXT_SUMMARY_MAX_CHARS {
    summary
  } else {
    summary[0:CONTEXT_SUMMARY_MAX_CHARS - 1].to_owned() + "…"
  }
}

///|
/// Quote a string as a JSON string literal (stable, minimal escaping), used
/// by the model-facing handle texts. Matches TS `JSON.stringify` on the
/// characters these texts can contain.
fn quote_json(value : String) -> String {
  let buf = StringBuilder()
  buf.write_char('"')
  for ch in value.iter() {
    match ch {
      '"' => buf.write_string("\\\"")
      '\\' => buf.write_string("\\\\")
      '\n' => buf.write_string("\\n")
      '\r' => buf.write_string("\\r")
      '\t' => buf.write_string("\\t")
      _ => buf.write_char(ch)
    }
  }
  buf.write_char('"')
  buf.to_string()
}

///|
/// Copy the content array so published messages never alias caller state.
fn copy_content(content : Array[ContentBlock]) -> Array[ContentBlock] {
  let next = []
  for block in content {
    next.push(block)
  }
  next
}

///|
/// Create one identified message. The content array is copied, mirroring the
/// TS freeze-before-publication contract. Source: `message.ts`
/// `createMessage` (id minting moved to the caller).
pub fn create_message(
  id~ : MessageId,
  role~ : Role,
  content~ : Array[ContentBlock],
  source~ : MessageSource,
) -> Message {
  { id, role, content: copy_content(content), source, }
}

///|
/// Create one identified user-role message. Source: `message.ts`
/// `createUserMessage`.
pub fn create_user_message(
  id~ : MessageId,
  content~ : Array[ContentBlock],
  source~ : MessageSource,
) -> Message {
  create_message(id~, role=User, content~, source~)
}

///|
/// Create one identified model-produced assistant message. The replay state
/// is stored on the model source. Source: `message.ts`
/// `createAssistantMessage`.
pub fn create_assistant_message(
  id~ : MessageId,
  content~ : Array[ContentBlock],
  provider~ : String,
  model~ : String,
  replay_state? : String? = None,
) -> Message {
  create_message(
    id~,
    role=Assistant,
    content~,
    source=Model(provider, model, replay_state),
  )
}

///|
/// Create one identified system-role message holding a rendered system
/// prompt assembled by `plugin`. Empty `text` records "no system prompt" and
/// produces no content block. Source: `message.ts` `createSystemMessage`.
pub fn create_system_message(
  id~ : MessageId,
  text~ : String,
  plugin~ : String,
) -> Message {
  let content = if text.length() == 0 { [] } else { [Text({ text, })] }
  create_message(id~, role=System, content~, source=Plugin(plugin, Undeclared))
}

///|
/// Input whose acceptance creates one tool-result message.
/// Source: `message.ts` `ToolResultMessageInput`.
pub(all) struct ToolResultMessageInput {
  call_id : ToolCallId
  content : Array[ContentBlock]
  is_error : Bool
}

///|
/// Create one identified tool-result message: a user-role message whose
/// model-facing content is exactly one tool-result block carrying call
/// correlation. Source: `message.ts` `createToolResultMessage`.
pub fn create_tool_result_message(
  id~ : MessageId,
  input~ : ToolResultMessageInput,
) -> Message {
  create_user_message(
    id~,
    content=[
      ToolResult({
        tool_call_id: input.call_id,
        content: copy_content(input.content),
        is_error: input.is_error,
      }),
    ],
    source=Tool(input.call_id),
  )
}
