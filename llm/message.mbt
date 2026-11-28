// Message value types and immutable construction helpers.
// Ported from deepseek-harness `packages/llm/llm/src/message.ts`.
//
// Deviations from the TS source, kept deliberate:
// - Branded ids (`MessageId`, `ToolCallId`) are plain `String` carriers via
//   `@util.Branded`; see `brand.mbt`.
// - `deepFreeze`/`structuredClone` have no MoonBit equivalent; structs here
//   are immutably shaped (no `mut` fields) and constructors never share the
//   caller's content array — they copy it. `freeze_message` states the one
//   remaining deep-copy obligation at its site.
// - Identity is caller-supplied (`id~`); the TS sources mint a random UUID
//   inside `createMessage`. A later util package will own UUID generation.
//
// Deviations introduced by the 0.2.1-rc.2 sync, all deliberate:
// - `Role` closes upstream's `MessageRoleMap` (system, developer, user,
//   assistant, tool) instead of the old three-role union.
// - Upstream removed the shared `plugin` source kind from `MessageSourceMap`
//   (each producer now declares its own kind). The port keeps
//   `Named(String, ContextForm)` as the structural stand-in for those
//   open producer-declared kinds, and adds the now-first-class
//   `SystemPrompt` variant; the sync contract fixes both choices.
// - `Message` carries `tool_call_id`/`is_error`, set only by
//   `create_tool_result_message` (upstream's first-class `ToolResultMessage`
//   role); tool-result content is the message's own `content`, no wrapper
//   block — upstream's `ToolResultBlock` is gone from `types.mbt`.
//
// Deviations introduced by the 0.2.3-alpha.2 sync, all deliberate:
// - Upstream's `SystemPromptSectionState` intersection type (shared `name`/
//   `noticeIndex` joined with an `active`/`retired` branch) becomes a struct
//   carrying a closed `SystemPromptSectionKind`; the union keeps the
//   `contentIndex`-only-when-active rule in the value instead of the wire.
// - Upstream's `complete?: true` / `reset?: true` are `Bool` fields set only
//   by the producer, the same `true`-only idiom as `ToolSchema.defer_loading`.
// - `extractTextContent`'s options object becomes optional arguments.

///|
/// The provider-neutral conversation role of one message. Closes upstream's
/// `MessageRoleMap`: every model-visible role has a durable Session event
/// and an adapter projection. Source: `message.ts` `MessageRoleMap`.
pub(all) enum Role {
  System
  /// Incremental agent session changes in conversation order, currently
  /// tool additions and removals.
  Developer
  User
  Assistant
  /// A first-class tool-role message carrying the result of one tool
  /// invocation.
  Tool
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
/// The `active`/`retired` branch of one system-prompt section record.
///
/// `Active` carries the source's ascending prompt order (code-unit name order
/// breaking ties) and the index of its actual text block in the containing
/// message's content, including empty text. `Retired` carries no canonical
/// instruction text, so it has no content index.
/// Source: `message.ts` `SystemPromptSectionState`'s `state` branch.
pub(all) enum SystemPromptSectionKind {
  Active(Int, Int)
  Retired
} derive(Eq, Debug)

///|
/// Keep the derived comparisons off the type's public method surface.
pub extend SystemPromptSectionKind with Eq::{not_equal, equal}

///|
pub extend SystemPromptSectionKind with @debug.Debug::{to_repr}

///|
/// One source's effective instructions and associated notices within a
/// system message.
/// Source: `message.ts` `SystemPromptSectionState`.
pub(all) struct SystemPromptSectionState {
  /// Stable registration name.
  name : String
  /// Whether this record supplies instructions or retires the source.
  state : SystemPromptSectionKind
  /// Indexes of source-associated replacement or retirement notices, disjoint
  /// from all other attributed blocks.
  notice_index : Array[Int]?
} derive(Eq, Debug)

///|
/// Keep the derived comparisons off the type's public method surface.
pub extend SystemPromptSectionState with Eq::{not_equal, equal}

///|
pub extend SystemPromptSectionState with @debug.Debug::{to_repr}

///|
/// One active section record: its name, prompt order, canonical text index,
/// and optional associated notice indexes.
pub fn active_section(
  name~ : String,
  order~ : Int,
  content_index~ : Int,
  notice_index? : Array[Int]? = None,
) -> SystemPromptSectionState {
  { name, state: Active(order, content_index), notice_index, }
}

///|
/// One retirement record: the source name and optional notice indexes.
pub fn retired_section(
  name~ : String,
  notice_index? : Array[Int]? = None,
) -> SystemPromptSectionState {
  { name, state: Retired, notice_index, }
}

///|
/// Metadata of a `system-prompt`-sourced system-role message.
///
/// `complete` marks exclusive guidance from this message onward; `reset` marks
/// an original admission that supersedes every previously admitted source.
/// `sections` maps each source to its instruction and notice blocks; it is
/// absent on legacy whole-prompt messages, which carry no attribution.
/// Source: `message.ts` `SystemPromptMessageSource`.
pub(all) struct SystemPromptSource {
  complete : Bool
  reset : Bool
  sections : Array[SystemPromptSectionState]?
} derive(Eq, Debug)

///|
/// Keep the derived comparisons off the type's public method surface.
pub extend SystemPromptSource with Eq::{not_equal, equal}

///|
pub extend SystemPromptSource with @debug.Debug::{to_repr}

///|
/// Build one system-prompt source record; omitted flags are the TS fields
/// being absent, and `sections` absent stays `None`.
pub fn system_prompt_source(
  complete? : Bool = false,
  reset? : Bool = false,
  sections? : Array[SystemPromptSectionState]? = None,
) -> SystemPromptSource {
  { complete, reset, sections, }
}

///|
/// Where a message (or injected content) came from. TS keeps this
/// merge-extensible via `MessageSourceMap` (each producer declares its own
/// kind in its own module; there is no shared catch-all `plugin` kind
/// anymore). The port closes the core vocabulary and keeps `Named` as the
/// structural stand-in for producer-declared kinds; model and tool sources
/// answer their role messages, user messages carry any producer's kind.
/// Source: `message.ts` `MessageSource` / `MessageSourceMap`.
pub(all) enum MessageSource {
  User
  /// A producer-declared source kind and its context form — the structural
  /// stand-in for upstream's open producer-declared source kinds. `kind` on
  /// the wire is the producer's own name, never the shared `plugin` tag.
  Named(String, ContextForm)
  /// Provider route and model id that produced the message, plus the
  /// lossless-JSON adapter replay state (opaque; empty string means absent).
  Model(String, String, String?)
  /// The `ToolCallId` whose result this tool-role message answers.
  Tool(ToolCallId)
  /// A system-role message produced by the system-prompt producer, carrying
  /// its admission flags and per-source section attribution.
  SystemPrompt(SystemPromptSource)
} derive(Eq, Debug)

///|
/// One immutable message representation shared by delivery, durable history,
/// and model requests. Source: `message.ts` `Message` / `MessageRoleMap`.
pub(all) struct Message {
  /// Stable identity preserved across every representation boundary.
  id : MessageId
  /// Provider-neutral conversation role.
  role : Role
  /// Exact model-facing blocks.
  content : Array[ContentBlock]
  /// Required source fields supplied by the producer.
  source : MessageSource
  /// Provider-issued id of the tool call this message answers; set only on
  /// tool-role messages (upstream `ToolResultMessage.toolCallId`).
  tool_call_id : ToolCallId?
  /// Whether the tool invocation failed; set only on tool-role messages
  /// (upstream `ToolResultMessage.isError`).
  is_error : Bool?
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
/// TS detach-before-publication contract. `tool_call_id` and `is_error` stay
/// `None`: only `create_tool_result_message` sets them. Source: `message.ts`
/// `createMessage` (id minting moved to the caller).
pub fn create_message(
  id~ : MessageId,
  role~ : Role,
  content~ : Array[ContentBlock],
  source~ : MessageSource,
) -> Message {
  {
    id,
    role,
    content: copy_content(content),
    source,
    tool_call_id: None,
    is_error: None,
  }
}

///|
/// Deep-copy one message so a stored reference can never observe later
/// caller mutations. TS `freezeMessage` is
/// `deepFreeze(structuredClone(message))` — publication freezes the message
/// AND detaches it from caller-owned arrays. MoonBit structs are immutably
/// shaped, but the content array is a
/// mutable alias, so the one remaining obligation is copying it (nested
/// blocks are values; with `ToolResultBlock` gone no block aliases an
/// array). The identity is preserved. Source: `message.ts` `freezeMessage`.
pub fn freeze_message(message : Message) -> Message {
  { ..message, content: copy_content(message.content), }
}

///|
/// Create one identified developer message: incremental agent session
/// changes in conversation order, currently tool additions and removals.
/// Source: `message.ts` `createDeveloperMessage`.
pub fn create_developer_message(
  id~ : MessageId,
  content~ : Array[ContentBlock],
  source~ : MessageSource,
) -> Message {
  create_message(id~, role=Developer, content~, source~)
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
/// prompt attributed to the system-prompt producer. Empty `text` records
/// "no system prompt" and produces no content block. Source: `message.ts`
/// `createSystemMessage` (the upstream `plugin` argument is gone with the
/// shared `plugin` source kind; the source is `SystemPrompt`).
pub fn create_system_message(id~ : MessageId, text~ : String) -> Message {
  let content = if text.length() == 0 { [] } else { [Text({ text, })] }
  create_message(
    id~,
    role=System,
    content~,
    source=SystemPrompt(system_prompt_source()),
  )
}

///|
/// Whether one UTF-16 code unit is JavaScript's `String.prototype.trim`
/// whitespace: the WhiteSpace and LineTerminator productions of ES2015+
/// (ASCII controls and space, NBSP, Ogham space, the U+2000..U+200A run,
/// U+202F, U+205F, U+3000, U+FEFF, and the line/paragraph separators).
/// Every member is a BMP code point, so a code-unit scan trims exactly the
/// same text as the code-point scan `.trim()` performs.
fn is_js_whitespace_unit(unit : UInt16) -> Bool {
  match unit {
    0x09 | 0x0A | 0x0B | 0x0C | 0x0D | 0x20 | 0x00A0 | 0x1680 => true
    0x2028 | 0x2029 | 0x202F | 0x205F | 0x3000 | 0xFEFF => true
    other => other >= 0x2000 && other <= 0x200A
  }
}

///|
/// Trim every JavaScript `String.prototype.trim` whitespace code unit from
/// both ends.
///
/// MoonBit's `String::trim` defaults to ASCII whitespace only, so upstream's
/// `.trim()` (which also removes NBSP, the U+2000..U+200A run, U+3000, and
/// the separators) needs this explicit scan; the sync's trim cases cover it.
fn js_trim(text : String) -> String {
  let length = text.length()
  let mut start = 0
  while start < length {
    match text.get(start) {
      Some(unit) => if is_js_whitespace_unit(unit) { start += 1 } else { break }
      None => break
    }
  }
  let mut end = length
  while end > start {
    match text.get(end - 1) {
      Some(unit) => if is_js_whitespace_unit(unit) { end -= 1 } else { break }
      None => break
    }
  }
  text[start:end].to_owned()
}

///|
/// Extract and join only text blocks in content order, preserving their
/// whitespace unless `trim` is set. Non-text blocks contribute neither text
/// nor separators; content is not modified.
/// Source: `message.ts` `extractTextContent` (added by the 0.2.3-alpha.2
/// sync; the consumers that now share it live in later stages).
pub fn extract_text_content(
  content : Array[ContentBlock],
  separator? : String = "",
  trim? : Bool = false,
) -> String {
  let texts : Array[String] = []
  for block in content {
    match block {
      Text(text) => {
        let value = if trim { js_trim(text.text) } else { text.text }
        // A trimmed block left empty adds no separator upstream either.
        if value.length() > 0 || !trim {
          texts.push(value)
        }
      }
      _ => ()
    }
  }
  texts.join(separator)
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
/// Create one identified tool-result message: a first-class tool-role
/// message answering one tool call. The result blocks are the message's own
/// content — upstream's wrapper `tool-result` block no longer exists — and
/// call correlation rides `tool_call_id`/`is_error`. Source: `message.ts`
/// `createToolResultMessage`.
pub fn create_tool_result_message(
  id~ : MessageId,
  input~ : ToolResultMessageInput,
) -> Message {
  {
    id,
    role: Tool,
    content: copy_content(input.content),
    source: Tool(input.call_id),
    tool_call_id: Some(input.call_id),
    is_error: Some(input.is_error),
  }
}
