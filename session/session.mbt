// Event-sourced session service: append-only session log, in-memory store, and
// the derived LLM message history. Persistence is a plugin concern (subscribe
// to the session event feed, drain on flush).
//
// Ported from deepseek-harness `packages/core/session/src/index.ts` (1453
// lines; the Session class and validators are ~900 of them).
//
// # Deviations introduced by the 0.2.1-rc.2 sync, all deliberate
//
// **Plugin records carry `Json` payloads.** Upstream's
// `appendPluginRecord<K extends keyof PluginRecordMap>` types each payload
// through the merge-extensible map; the port takes `Json` and applies the
// grammar check plus the lossless-JSON snapshot (see
// `snapshot_json_value`/`copy_json`), leaving payload validation to the owner
// exactly as upstream's stored-record rule does. The "not losslessly
// JSON-serializable" rejection (`plugin-records.spec.ts:104`, a `NaN`
// payload) is unrepresentable against the typed `Json` and is declared in
// that test's header.
// **`toolHistory()` snapshots are cached copies.** The TS projection
// deep-freezes its history and hands out the frozen reference; the port
// returns deep copies from a dirty-flagged cache (`tool_history.mbt`), so
// consecutive reads with no intervening event return the same value.
// **`OPEN_TURN` is gone.** Fork no longer rejects a boundary inside an open
// turn: `build_fork_seed` closes the tail with `forked`-cause synthetic
// events, and the fork error code loses its `OpenTurn` variant with it.
// **`attachments` is an id-keyed three-state map, not a `WeakMap`.** The TS
// `WeakMap<Session, SessionEntry | null>` distinguishes an independent
// Session (absent key), a store-owned but unentered Session (`null`), and an
// entered one (the entry). The port keys by `Session::identity` and spells the
// same three states as `None` / `Some(Unentered)` / `Some(Entered(entry))`.
// **Payload getters have no port.** The TS reads `publicationEntry()` before
// and after snapshotting because a payload property getter can detach or adopt
// the Session mid-append. A typed `SessionEventData` / `Json` payload is a
// value with no getter to reenter through, so each append checks membership
// once and the "payload evaluation transfers the Session to a store" cases
// (`store-membership.spec.ts`) have no constructible counterpart here.
// **Batch members have no holes.** The TS batch form rejects a sparse array
// ("session batch has an empty member at index N", `append.spec.ts:9`); a
// MoonBit `Array` has a value in every slot, so that rejection has no
// producer. Everything else about the batch contract is ported: the whole
// batch is snapshotted and validated before any sequence is assigned, sequences
// are contiguous from the log length, the surface is prepared against the
// combined window so one member may replace or reference an earlier member of
// the same batch, publication happens only after every event entered the log,
// and each published member observes the complete batch through
// `current_batch_publication`.
// **The TS `SessionEventInput` tuple is one record.** A `[type, data, opts?]`
// tuple can restrict `opts` by type; the port's `SessionAppendInput` carries
// the payload and intent, derives the type from the payload, and lets
// `surface.mbt` reject surface metadata on log-only types at admission.
//
// # Deviations from the TS source, all deliberate
//
// **No Cordis, no scope.** `index.ts` reaches outside this package for four
// things the port does not have on this branch: `Context`/`Service` (the store
// is a `Service`), `ctx.events.dispatch` (the publication hooks),
// `ctx.logger.warn` (observer containment), and `scopeOf`/`scopeTarget` (the
// scoped-dispatch carrier). The port replaces them with the smallest
// synchronous equivalents and drops what has no equivalent:
//   * `SessionStore` is a plain constructible value (`SessionStore::new`), not
//     a container-managed service. Registration is explicit:
//     `on_created` / `on_event` / `on_disposed` / `on_flush`. Listener ordering
//     is registration order. The callback set for one publication is snapshotted
//     ONCE, at the start of that publication's dispatch, so a listener
//     registered while the feed is unwinding does not receive the event being
//     published. Cordis resolves the same set *before* the log push; the port
//     snapshots it *after* the push, at the top of the post-commit dispatch.
//     The two are observably identical — no listener can run between the
//     snapshot and the push in either — and the ordering the spec pins is that a
//     listener sees the event already committed.
//   * Async listener settlement has no synchronous counterpart. The TS code
//     observes a returned promise and logs its rejection; the port's listeners
//     are synchronous, so the rejection path (`session.spec.ts:1712`,
//     `:1732`, `:1531`) has no ported case and the "listener rejected" warning
//     text has no producer. The synchronous half of containment is ported.
//   * `ctx.logger.warn` becomes a settable `warning_sink`, defaulting to a
//     no-op. The TS text is `session "<id>": <name> listener threw:
//     ${String(error)}`; `String(Error)` renders "Error: <message>", a JS
//     artifact, so the port emits `session "<id>": <name> listener threw:
//     <message>`.
//   * Cordis's `internal/dispatch` instrumentation hook is container-internal
//     and has no port. `session.spec.ts:1564`, `:1605`, `:1644`, `:1683` test it
//     directly and therefore have no ported counterpart; the *ordering* they
//     pin (the candidate is fully validated before the log changes, and a
//     deferred detach lands after publication unwinds) is ported and tested.
//   * `scopeOf`/`scopeTarget` are absent, so a session has no owner scope and
//     no scope-filtered dispatch. `scoped.spec.ts`'s three carrier cases test
//     exactly that and are not ported; its `flush()` cases are, minus the
//     parallel-await ordering.
//   * `flush()`: `Promise.allSettled` has no synchronous counterpart. The port
//     dispatches every listener sequentially, remembers the FIRST failure, and
//     raises it after the last listener has run. That keeps the observable
//     policy the spec pins — a synchronous failure never starves later
//     listeners (`scoped.spec.ts:129`) — while dropping the "after every
//     listener SETTLES" clause, which needs promises. Consumers that flush
//     themselves must now come through `SessionStore::flush`; there is no raw
//     dispatch to bypass it with.
//
// **Timestamps are injected.** `Date.now()` appears at `index.ts:150`, `:744`
// and `:1035`. The port threads one `SessionClock` through the store and the
// session, defaulting to `default_session_clock` (the host's epoch
// milliseconds). Every test injects a deterministic clock, which is what makes
// `created_at`, `event.time`, and the derived cache reproducible.
//
// **No `deepFreeze`, no `structuredClone`.** Following the precedent the
// base-types gate set (see `util/values.mbt` and `surface.mbt`), the port does
// not pretend to freeze: a `SessionEvent` is structurally immutable (no `mut`
// fields) but MoonBit cannot stop a caller mutating a nested array, so no
// `Object.isFrozen` assertion and no `TypeError`-on-write case is ported.
// `structuredClone` DOES have a counterpart, because it carries behavior the
// spec depends on, and it applies in BOTH directions of the session API:
//   * `Session::create` (and therefore `SessionStore::create` / `fork`, which
//     route through it) deep-copies its seed (`copy_event`), so a forked child
//     shares no mutable container with its parent.
//   * `Session::append` deep-copies its payload and its `sourceEventSeqs`
//     (`copy_event_data`) before validation, so a caller that mutates what it
//     passed, after `append` returns, cannot reach the committed event
//     (`index.ts:729` / `:733`).
//   * `Session::from_restore` is the one path that ADOPTS rather than copies,
//     matching `index.ts`'s restore contract ("independently owned or deeply
//     frozen seed"); the port cannot verify that precondition, which the
//     `restored` mode documents.
//
// **Typed payloads make the JSON-shape checks unreachable.** `validateSessionHeader`
// rejects a non-record, a `seedLength` field, a non-string `cwd`, a non-boolean
// `isSeeded`, an unknown `origin`, and a non-integer `createdAt`; the port's
// `SessionHeader` is a typed record whose field types rule all of those out
// except the value-level checks it keeps (version, id match, non-negative
// `created_at`/`delegationDepth`, absolute `cwd`). The TS
// `assertSessionEventEnvelope` (`index.ts:199`) exists to validate a raw JSON
// seed; `SessionEventData` is a closed typed enum, so only its value-level rules
// survive. The seed "not losslessly JSON-serializable" rejections
// (`session.spec.ts:650`, `:736`, `:751`, `:771`) have no producer here.
//
// **Raw-JSON seed hazards are unrepresentable, one class at a time.** The seed
// boundary in TS validates values that arrive as untyped JSON, so it has to
// defend against three hazards that a typed `SessionEvent` cannot carry, and
// each spec case that exercises one is therefore absent here:
//   * **Sparse arrays** (`session.spec.ts:603`, `:614`): a JS array with a hole
//     is rejected because `JSON.stringify` writes the hole as `null`. A MoonBit
//     `Array` has no hole — every slot holds a value — so no fixture can build
//     one.
//   * **Accessor properties** (`session.spec.ts:719`, `:797`, `:911`, `:960`):
//     the TS one-pass snapshot exists so a getter cannot return one value to
//     validation and another to storage, and the specs assert the getter is read
//     exactly once. A MoonBit record field is a slot, not a property read: there
//     is no getter to call twice, and reading a field is not an observable
//     effect.
//   * **Exotic prototypes** (`session.spec.ts:751`, `:771`, `:784`): the TS
//     rejects a class instance whose prototype is neither `Object.prototype` nor
//     `null`, because the snapshot would silently erase the prototype. A MoonBit
//     struct has no prototype chain, so "plain JSON record" is a type-level fact
//     and there is nothing to reject or accept.
//
// **Seed validation order differs from the TS.** The port checks seq contiguity
// before the payload/shape checks, while the TS checks the envelope shape
// (`index.ts:578`) before contiguity (`:579-581`). The ACCEPTED set is identical
// — the same seeds are admitted and the same seeds are refused — but a seed that
// is invalid in both ways produces the contiguity message here and the envelope
// message there.
//
// **A closed `SessionHeader` drops unknown durable fields.** `session.spec.ts:1190`
// pins that an opaque logical header field (`extension`) survives a round trip;
// the TS header is an open record, so it can. The port's `SessionHeader` is a
// closed typed record with no such field, so a durable header carrying one is
// accepted and that field is dropped. Nothing in the port reads it, and no
// other ported case depends on it.
//
// **`assertNever`'s closed-union exhaustion guard is a `match` arm.** The TS
// code needs `default: assertNever(...)` because its unions are merge-extensible
// at runtime; MoonBit checks a `match` over a closed enum for exhaustiveness at
// compile time, so the guard has no call site.
//
// **Not ported from `index.ts`.** `SessionSeedEventState`'s aliasing
// distinction as a *behavioral* difference (both modes validate identically
// here; only the copy differs) and the typert lookup registration, which needs
// the typert registry. `addSessionEvent`'s per-type `deepFreeze` switch is
// folded into `adopt_session_event`'s validation: there is no freeze to apply.

///|
/// A millisecond clock, read when a session needs "now".
///
/// Injected rather than called directly so a session's timestamps (and
/// therefore its derived-message cache) are reproducible: every TS
/// `Date.now()` site (`index.ts:150`, `:744`, `:1035`) reads this instead.
pub type SessionClock = () -> Int64

///|
/// The process clock: milliseconds since the Unix epoch, matching the TS
/// `Date.now()` domain.
pub fn default_session_clock() -> Int64 {
  @env.now().reinterpret_as_int64()
}

///|
/// One session-layer rejection.
///
/// TS throws plain `Error` for every lifecycle, header, append, seed and
/// surface rejection, and a distinct `SessionForkError` (carrying a code) for
/// fork rejections. A MoonBit function declares a single error type, so both
/// live here: `Rejected` is the plain-`Error` arm, `SessionForkError` is the
/// typed arm, and `SessionStore::fork` raises the same type as everything else.
/// Source: `index.ts:894` `SessionForkError` + the `throw new Error(...)` sites.
pub(all) suberror SessionError {
  /// A rejected lifecycle, header, append, seed, or surface operation.
  Rejected(String)
  /// A fork rejection carrying the TS `SessionForkErrorCode`.
  SessionForkError(String, SessionForkErrorCode)
}

///|
/// The message of one session rejection.
pub fn SessionError::message(self : SessionError) -> String {
  match self {
    Rejected(message) => message
    SessionForkError(message, _) => message
  }
}

///|
/// The fork code of one session rejection, when it is a fork rejection.
pub fn SessionError::fork_code(self : SessionError) -> SessionForkErrorCode? {
  match self {
    Rejected(_) => None
    SessionForkError(_, code) => Some(code)
  }
}

///|
pub impl Show for SessionError with fn output(self, logger) {
  logger.write_string(self.message())
}

///|
/// Rejection codes for session forking: the fork source id is unknown to the
/// live store (`SESSION_NOT_FOUND`) or names a session object that is not the
/// store's live instance (`SESSION_NOT_LIVE`); the requested child id is
/// already taken (`SESSION_ALREADY_EXISTS`); or the boundary is not a
/// contiguous existing seq (`INVALID_BOUNDARY`).
/// Source: `index.ts:1034` `SessionForkErrorCode`. The baseline's `OPEN_TURN`
/// code is gone: a boundary inside an open turn now receives synthetic fork
/// closers (`fork.mbt`) instead of a rejection.
pub(all) enum SessionForkErrorCode {
  SessionNotFound
  SessionNotLive
  SessionAlreadyExists
  InvalidBoundary
} derive(Eq, Debug)

///|
/// The TS wire spelling of one fork code.
/// Source: `index.ts:1035-1038` — the string-literal union members.
pub fn SessionForkErrorCode::code(self : SessionForkErrorCode) -> String {
  match self {
    SessionNotFound => "SESSION_NOT_FOUND"
    SessionNotLive => "SESSION_NOT_LIVE"
    SessionAlreadyExists => "SESSION_ALREADY_EXISTS"
    InvalidBoundary => "INVALID_BOUNDARY"
  }
}

///|
/// The event-type name of one event payload.
///
/// The TS `Session.append` takes the type and the data as two arguments; the
/// port derives the name from the payload, so it must agree with
/// `SessionEvent::event_type` (`types.mbt`). Kept package-private: it is a
/// `match` over the same closed enum, not a second public spelling.
fn session_event_data_type(data : SessionEventData) -> String {
  match data {
    TurnStart(_) => "turn/start"
    TurnEnd(_) => "turn/end"
    StepStart(_) => "step/start"
    StepEnd(_) => "step/end"
    UserMessage(_) => "user/message"
    SystemMessage(_) => "system/message"
    DeveloperMessage(_) => "developer/message"
    AssistantMessage(_) => "assistant/message"
    AssistantAttempt(_) => "assistant/attempt"
    ToolCall(_) => "tool/call"
    ToolResult(_) => "tool/result"
    RequestHeader(_) => "request/header"
    RequestContextRecord(_) => "request/context"
    SessionEndSeed(_) => "session/end-seed"
    AgentInboxSpliced(_) => "agent/inbox/spliced"
    Extension(name, _) => name
  }
}

///|
/// Validate one detached creation header.
/// Source: `index.ts:92` `validateSessionHeader`. The "not a plain JSON
/// record", `seedLength`, and field-type rejections are unrepresentable against
/// a typed `SessionHeader` (see the file header); the value rules below are the
/// ones that survive.
fn validate_session_header(
  id : SessionId,
  input : SessionHeader,
) -> SessionHeader raise SessionError {
  if input.version != SESSION_FORMAT_VERSION {
    raise Rejected(
      "session header version must be \{SESSION_FORMAT_VERSION}, got \{input.version}",
    )
  }
  if input.id != id {
    raise Rejected(
      "session header id \"\{input.id.value}\" does not match session id \"\{id.value}\"",
    )
  }
  if input.created_at < 0L {
    raise Rejected(
      "session header createdAt must be a non-negative safe integer",
    )
  }
  match input.cwd {
    Some(cwd) =>
      // Storage backends key directories off `cwd`; the absolute-path rule —
      // including its platform-union policy — is `@util.is_absolute_path`
      // (`util/paths.mbt`), shared with the released format admission.
      if !@util.is_absolute_path(cwd) {
        raise Rejected(
          "session header cwd must be an absolute path, got \"\{cwd}\"",
        )
      }
    None => ()
  }
  match input.delegation_depth {
    Some(depth) =>
      if depth < 0 {
        raise Rejected(
          "session header delegationDepth must be a non-negative safe integer",
        )
      }
    None => ()
  }
  input
}

///|
/// Detach, validate, and freeze the creation metadata published by a session.
/// Source: `index.ts:148` `snapshotSessionHeader`. The TS `snapshotJsonValue`
/// guard rejects a non-JSON header; a typed `SessionHeader` is JSON by
/// construction, so only the defaulting and validation remain.
fn snapshot_session_header(
  id : SessionId,
  source : SessionHeader?,
  clock : SessionClock,
) -> SessionHeader raise SessionError {
  let header = match source {
    Some(header) => header
    None =>
      {
        version: SESSION_FORMAT_VERSION,
        id,
        created_at: clock(),
        cwd: None,
        parent_session: None,
        is_seeded: false,
        origin: None,
        delegation_depth: None,
        agent_preset: None,
      }
  }
  validate_session_header(id, header)
}

///|
/// Copy one message, detaching its content array. Every `ContentBlock` is a
/// value — with the wrapper `ToolResult` block gone in this sync, no block
/// aliases an array — so the content array itself is the only container to
/// detach.
fn copy_message(message : @llm.Message) -> @llm.Message {
  { ..message, content: message.content.copy(), }
}

///|
/// Deep-copy one JSON value, detaching every array and object.
///
/// `@util.snapshot_json_value` is the same relation with the lossless-JSON
/// validation in front; here the value already came from a typed field, so only
/// the detach is needed. A value it rejects cannot occur, and the identity
/// fallback makes that explicit rather than panicking.
fn copy_json(value : Json) -> Json {
  match @util.snapshot_json_value(value) {
    Some(copy) => copy
    None => value
  }
}

///|
/// Copy one stream chunk, detaching a replay envelope. `BlockEnd` carries a
/// `ContentBlock`, which is a value with no aliased container since the
/// wrapper `ToolResult` block left the vocabulary, so only the envelope's
/// block list detaches. `FinishReason` itself carries no array (`LlmFailure`
/// is all scalars), so the reason is shared.
fn copy_stream_chunk(chunk : @llm.StreamChunk) -> @llm.StreamChunk {
  match chunk {
    Finish(reason, envelope) => Finish(reason, copy_envelope(envelope))
    _ => chunk
  }
}

///|
/// Copy one replay envelope, detaching its block list.
fn copy_envelope(envelope : @llm.ReplayEnvelope?) -> @llm.ReplayEnvelope? {
  match envelope {
    Some(envelope) =>
      Some({ ..envelope, blocks: copy_strings(envelope.blocks), })
    None => None
  }
}

///|
/// Copy an optional string list.
fn copy_strings(values : Array[String]?) -> Array[String]? {
  match values {
    Some(values) => Some(values.copy())
    None => None
  }
}

///|
/// Copy one assistant stream record, detaching every array it carries.
fn copy_stream_record(
  record : @llm.AssistantStreamRecord,
) -> @llm.AssistantStreamRecord {
  match record {
    @llm.Run(@llm.TextRun(time0, index, dt, texts)) =>
      @llm.Run(@llm.TextRun(time0, index, dt.copy(), texts.copy()))
    @llm.Run(@llm.ReasoningRun(time0, index, dt, texts)) =>
      @llm.Run(@llm.ReasoningRun(time0, index, dt.copy(), texts.copy()))
    @llm.Run(@llm.ToolCallRun(time0, index, dt, call_id, name, texts)) =>
      @llm.Run(
        @llm.ToolCallRun(time0, index, dt.copy(), call_id, name, texts.copy()),
      )
    @llm.Chunk(time, chunk) => @llm.Chunk(time, copy_stream_chunk(chunk))
  }
}

///|
/// Copy one tool schema, detaching its parameter JSON.
fn copy_tool_schema(schema : @llm.ToolSchema) -> @llm.ToolSchema {
  { ..schema, parameters: copy_json(schema.parameters), }
}

///|
/// Copy one epoch header, detaching its tool list.
fn copy_epoch_header(header : EpochHeader) -> EpochHeader {
  {
    config: header.config,
    adapter_defaults: header.adapter_defaults,
    tools: match header.tools {
      Some(tools) => Some(tools.map(copy_tool_schema))
      None => None
    },
  }
}

///|
/// Deep-copy one event payload, detaching every mutable container it reaches.
///
/// The `match` is exhaustive over the closed `SessionEventData` enum, so the
/// set of containers copied here is exactly the set a payload can hold: the
/// message's `content`, an embedded assistant stream, a request header's tool
/// schemas, a tool result's `meta`, and an extension's raw `Json`.
/// Source: `index.ts:195` `structuredClone`; `index.ts:729`
/// `snapshotJsonValue(data)` on the append path.
fn copy_event_data(data : SessionEventData) -> SessionEventData {
  match data {
    TurnStart(data) => TurnStart(data)
    TurnEnd(data) => TurnEnd(data)
    StepStart(data) => StepStart(data)
    StepEnd(data) => StepEnd(data)
    UserMessage(message) => UserMessage(copy_message(message))
    SystemMessage(data) =>
      SystemMessage({ ..data, message: copy_message(data.message), })
    DeveloperMessage(data) =>
      DeveloperMessage({ ..data, message: copy_message(data.message), })
    AssistantMessage(data) =>
      AssistantMessage({
        ..data,
        message: copy_message(data.message),
        stream: data.stream.map(copy_stream_record),
      })
    AssistantAttempt(data) =>
      AssistantAttempt({ ..data, stream: data.stream.map(copy_stream_record), })
    ToolCall(data) => ToolCall(data)
    ToolResult(data) =>
      ToolResult({
        ..data,
        message: copy_message(data.message),
        meta: match data.meta {
          Some(meta) => Some(copy_json(meta))
          None => None
        },
      })
    RequestHeader(data) =>
      RequestHeader({ ..data, header: copy_epoch_header(data.header), })
    RequestContextRecord(data) => RequestContextRecord(data)
    SessionEndSeed(data) => SessionEndSeed(data)
    // The inserted messages are the caller's own values, so the copy detaches
    // them the same way every other message-bearing payload does.
    AgentInboxSpliced(data) =>
      AgentInboxSpliced({ ..data, inserted: data.inserted.map(copy_message), })
    Extension(name, value) => Extension(name, copy_json(value))
  }
}

///|
/// Deep-copy one event so a snapshotting constructor detaches its seed from the
/// caller.
///
/// Source: `index.ts:195` `structuredClone` on the seed path. The TS operation
/// is total; this one covers every container the typed payload can reach, which
/// is a closed set — a `SessionEvent` has no plugin-owned reference that this
/// `match` does not see, because `Extension` carries `Json`.
fn copy_event(event : SessionEvent) -> SessionEvent {
  let source_event_seqs = match event.source_event_seqs {
    Some(seqs) => Some(seqs.copy())
    None => None
  }
  { ..event, data: copy_event_data(event.data), source_event_seqs, }
}

///|
/// The wire name of one message role, for the rejection texts below.
fn role_name(role : @llm.Role) -> String {
  match role {
    @llm.System => "system"
    @llm.Developer => "developer"
    @llm.User => "user"
    @llm.Assistant => "assistant"
    @llm.Tool => "tool"
  }
}

///|
/// The role each surface event type's message must carry.
/// Source: `index.ts:320` `MESSAGE_ROLE_BY_TYPE`.
fn expected_message_role(type_name : String) -> @llm.Role {
  match type_name {
    "system/message" => @llm.System
    "developer/message" => @llm.Developer
    "user/message" => @llm.User
    "assistant/message" => @llm.Assistant
    _ => @llm.Tool
  }
}

///|
/// Validate only the event-specific invariants needed to safely replay a
/// message.
///
/// Source: `index.ts:328` `assertMessageEventShape`. The TS reader walks a raw
/// record, so it also rejects a missing/`null` message, a non-object `source`,
/// and a non-array `content`; the port's payloads are typed, leaving the
/// value-level rules below: a non-empty message id, the per-type role, the
/// source kind the type requires, and the tool-result correlation.
fn assert_message_event_shape(
  event : SessionEvent,
  subject : String,
) -> Unit raise SessionError {
  let (message, type_name) = match event.data {
    SystemMessage(data) => (data.message, "system/message")
    DeveloperMessage(data) => (data.message, "developer/message")
    UserMessage(message) => (message, "user/message")
    AssistantMessage(data) => (data.message, "assistant/message")
    ToolResult(data) => (data.message, "tool/result")
    _ => return
  }
  if message.id.value == "" {
    raise Rejected("\{subject} lacks an identified message")
  }
  let expected_role = expected_message_role(type_name)
  if message.role != expected_role {
    raise Rejected(
      "\{subject} message must have role \"\{role_name(expected_role)}\"",
    )
  }
  match type_name {
    "system/message" =>
      // System prompts belong to the system-prompt producer; the retired
      // plugin-attributed shape is refused at every adoption boundary.
      match message.source {
        @llm.SystemPrompt(_) => ()
        _ => raise Rejected("\{subject} message must have system-prompt source")
      }
    "assistant/message" =>
      match message.source {
        @llm.Model(provider, model, _) =>
          if provider == "" || model == "" {
            raise Rejected("\{subject} message must have model source")
          }
        _ => raise Rejected("\{subject} message must have model source")
      }
    "tool/result" => {
      let call_id = match message.source {
        @llm.Tool(call_id) =>
          if call_id.value == "" {
            raise Rejected("\{subject} message must have tool source")
          } else {
            call_id
          }
        _ => raise Rejected("\{subject} message must have tool source")
      }
      // The tool-result message answers the call its source names; the
      // content itself is the message's own and stays unconstrained here.
      match message.tool_call_id {
        Some(id) =>
          if id != call_id {
            raise Rejected("\{subject} message has mismatched tool call ids")
          }
        None =>
          raise Rejected("\{subject} message has mismatched tool call ids")
      }
    }
    _ => ()
  }
}

///|
/// Validate the fields restored Session lifecycle logic reads directly, without
/// replaying the embedded assistant stream.
/// Source: `index.ts:279` `assertAssistantSettlementShape`. The TS also rejects
/// a non-integer or negative-zero `turn`/`step`; `Int` rules the first out and
/// a negative-zero `Int` is zero, so only the non-negativity rule remains.
fn assert_assistant_settlement_shape(
  turn : Int,
  step : Int,
  subject : String,
) -> Unit raise SessionError {
  if turn < 0 || step < 0 {
    raise Rejected("\{subject} has invalid settlement fields")
  }
}

///|
/// Validate adapter-default markers imported from a durable request header.
/// Source: `index.ts:296` `assertAdapterDefaults`. The TS also rejects unknown
/// keys and any marker that is not `true`; the port's flag type admits neither,
/// leaving the "a flag claims a field the config does not carry" rule.
fn assert_adapter_defaults(
  header : EpochHeader,
  subject : String,
) -> Unit raise SessionError {
  match header.adapter_defaults {
    None => ()
    Some(defaults) => {
      if defaults.reasoning_effort && header.config.reasoning_effort is None {
        raise Rejected("\{subject} has invalid adapterDefaults")
      }
      if defaults.max_tokens && header.config.max_tokens is None {
        raise Rejected("\{subject} has invalid adapterDefaults")
      }
    }
  }
}

///|
/// Reject obsolete request headers and malformed messages at the seed/load
/// boundary.
/// Source: `index.ts:242` `assertCurrentLlmShape`. The TS `reason` membership
/// test and the `startsSeries` marker test are unrepresentable — the port's
/// `RequestHeaderReason` is that closed set and its `starts_series` is the
/// {absent, true} encoding (see `types.mbt`) — so both are compile-time facts.
fn assert_current_llm_shape(
  event : SessionEvent,
  type_name : String,
  index : Int,
) -> Unit raise SessionError {
  let subject = "seed \{type_name} at index \{index}"
  match event.data {
    RequestHeader(data) => {
      let config = data.header.config
      if config.provider == "" || config.model == "" {
        raise Rejected("\{subject} lacks provider/model")
      }
      match config.reasoning_effort {
        Some(effort) =>
          if effort.value == "" {
            raise Rejected("\{subject} has an invalid reasoningEffort")
          }
        None => ()
      }
      assert_adapter_defaults(data.header, subject)
    }
    AssistantAttempt(data) =>
      assert_assistant_settlement_shape(data.turn, data.step, subject)
    AssistantMessage(data) => {
      assert_message_event_shape(event, subject)
      assert_assistant_settlement_shape(data.turn, data.step, subject)
    }
    SystemMessage(_) | DeveloperMessage(_) | UserMessage(_) | ToolResult(_) =>
      assert_message_event_shape(event, subject)
    _ => ()
  }
}

///|
/// Validate an exclusively owned event across a trusted boundary.
///
/// Source: `index.ts:166` `adoptSessionEvent`. The TS returns the same object
/// with a deeply frozen message; the port returns the same object having
/// validated it, because there is nothing to freeze (see the file header).
/// `adopt_session_event` never copies — use `snapshot_session_event` when
/// exclusive ownership is not guaranteed.
pub fn adopt_session_event(
  event : SessionEvent,
) -> SessionEvent raise SessionError {
  let subject = "session event at seq \{event.seq.value}"
  match validate_session_event_data(event, subject) {
    Ok(_) => ()
    Err(error) => raise Rejected(error.message())
  }
  match validate_surface_metadata(event) {
    Ok(_) => ()
    Err(error) => raise Rejected(error.message())
  }
  assert_message_event_shape(event, subject)
  event
}

///|
/// Detach one event while preserving the validated-message contract.
/// Source: `index.ts:194` `snapshotSessionEvent`.
pub fn snapshot_session_event(
  event : SessionEvent,
) -> SessionEvent raise SessionError {
  adopt_session_event(copy_event(event))
}

///|
/// How a session's constructor seed enters the log.
///
/// TS threads a `'snapshot' | SessionSeedEventState` union through the private
/// constructor; the port makes the two cases explicit so the `snapshot` mode
/// cannot be confused with a restored aliasing state.
/// Source: `index.ts:557` the `mode` parameter.
priv enum SeedMode {
  /// Detached copy: validate and deep-copy each event, then own it.
  Snapshot
  /// Adopt an independently owned (or frozen) seed without copying it.
  Restored
}

///|
/// One exact identity for store attachment, minted per `Session`.
///
/// TS keys its module-private `attachments` `WeakMap` by the Session OBJECT.
/// A MoonBit map cannot be keyed by object identity, so the port mints this
/// token at construction and uses it as the key; it is what
/// `SessionStore::liveEntryFor` compares when it decides whether a session
/// object really is the store's live instance.
priv struct IdentityCounter {
  mut value : Int
}

///|
/// The process-wide identity source. Shared so two sessions can never collide.
let identity_counter : IdentityCounter = { value: 0, }

///|
/// Mint the next session identity.
fn next_identity() -> Int {
  identity_counter.value = identity_counter.value + 1
  identity_counter.value
}

///|
/// An event-sourced session: an append-only log of `SessionEvent`s.
///
/// Plain value (not a service) — create live instances via
/// `SessionStore::create` and detached instances via `Session::create`.
/// Seeding with an existing event log replays or forks a session.
/// Source: `index.ts:446` `Session`.
pub(all) struct Session {
  /// The append-only log. The `SurfaceManager` holds this same array, which is
  /// what makes an incremental surface transition see each commit.
  priv log : Array[SessionEvent]
  /// Single incremental owner of surface acceptance and projection state.
  priv surface_manager : SurfaceManager
  /// Detached creation metadata. Kept out of the event log — it is a storage
  /// concern, not replayable conversation state.
  header : SessionHeader
  /// Number of leading events inherited from this Session's fork parent.
  inherited_event_count : SessionLogOffset
  /// The constructor seed length (0 without one), before any marker appended
  /// during construction. See the TS doc for why it differs from
  /// `inherited_event_count`: a fork seed can already contain the child's
  /// inherited marker and synthetic closers, and a resumed session's seed is
  /// its full stored log while the inherited count keeps the durable fork cut.
  first_live_seq : SessionLogOffset
  /// First event produced for this object lifecycle. A new fork includes its
  /// child-owned seed marker and closers; a restored Session starts after its
  /// complete stored prefix. This in-process capture offset is not persisted.
  /// Source: `index.ts:578` `firstLifecycleSeq`.
  first_lifecycle_seq : SessionLogOffset
  /// Module-private store-attachment identity.
  priv identity : Int
  /// Injected clock, read by `append` and by a synthesized header.
  priv clock : SessionClock
  /// Cached fold of the request-header events — see `request_header`.
  priv mut header_fold : EpochHeader?
  /// Log position (events consumed) the header fold has reached.
  priv mut header_fold_seq : Int
  /// Cached fold of `request/context` events.
  priv mut context_fold : RequestContext?
  /// Log position the context fold has reached.
  priv mut context_fold_seq : Int
  /// Cached historical tool definitions and updates for request projection —
  /// see `tool_history`.
  priv tool_history_projection : ToolHistoryProjection
  /// Index of the next committed event not yet consumed by the tool-history
  /// fold.
  priv mut tool_history_seq : Int
  /// The derived-message cache: projections, extended per unseen node.
  priv mut derived : Array[@llm.Message]
  /// Surface position (nodes projected) the cache has reached.
  priv mut derived_nodes : Int
  /// `SurfaceManager.contentGeneration` the cache was built under.
  priv mut derived_generation : Int
  /// The event whose `session/event` publication is unwinding inside a batch,
  /// or `None` outside one. Source: `index.ts:678` `batchPublication`.
  priv mut batch_publication : SessionEvent?
}

///|
/// The ordered surface over this session's event log.
/// Source: `index.ts:452` `get surface`.
pub fn Session::surface(self : Session) -> SessionSurface {
  self.surface_manager
}

///|
/// The session identity, read from its durable header's single copy.
/// Source: `index.ts:470` `get id`.
pub fn Session::id(self : Session) -> SessionId {
  self.header.id
}

///|
/// The next event's sequence number — always the log length (the
/// `seq = log.length` contiguity contract).
/// Source: `index.ts:678` `get seq`.
pub fn Session::seq(self : Session) -> SessionLogOffset {
  offset_of(self.log.length())
}

///|
/// The event whose `session/event` publication is unwinding inside a batch, or
/// `None` outside one. A listener reads this to tell one member of a batch from
/// the single-event form; the log and surface already hold the complete batch
/// for every member.
/// Source: `index.ts:682` `get currentBatchPublication`.
pub fn Session::current_batch_publication(self : Session) -> SessionEvent? {
  self.batch_publication
}

///|
/// Snapshot one live append input before any sequence is assigned.
/// Source: `index.ts:737` `snapshotAppend`. The TS rejects a payload or surface
/// intent that is not losslessly JSON-serializable; a typed payload is JSON by
/// construction, so only the detach remains.
fn snapshot_append_input(input : SessionAppendInput) -> SessionAppendInput {
  {
    data: copy_event_data(input.data),
    surface_op: input.surface_op,
    source_event_seqs: match input.source_event_seqs {
      Some(seqs) => Some(seqs.copy())
      None => None
    },
  }
}

///|
/// One profile of a `Session` that names the surface type it hands back.
///
/// TS calls the getter's type `SessionSurface`; the port has no structural
/// interface, so this alias is the name that documentation and callers use.
pub type SessionSurface = SurfaceManager

///|
/// Create a detached session by validating and snapshotting borrowed seed
/// events and storage metadata.
/// Source: `index.ts:510` `Session.create`.
pub fn Session::create(
  id : SessionId,
  seed? : Array[SessionEvent],
  header? : SessionHeader,
  inherited_event_count? : SessionLogOffset,
  projections? : Array[&SessionMessageProjection],
  clock? : SessionClock,
) -> Session raise SessionError {
  Session::build(
    id,
    seed,
    header,
    Snapshot,
    inherited_event_count,
    projections,
    clock,
  )
}

///|
/// Restore a detached session by adopting an independently owned seed.
/// Runtime-required event fields, envelopes, sequence continuity, surface
/// transitions, and header fields are validated without copying.
/// Source: `index.ts:535` `Session.fromRestore`. The TS prototype check on the
/// supplied header is unrepresentable against a typed record.
pub fn Session::from_restore(
  id : SessionId,
  seed : Array[SessionEvent],
  header : SessionHeader,
  inherited_event_count : SessionLogOffset,
  event_state : SessionSeedEventState,
  projections? : Array[&SessionMessageProjection],
  clock? : SessionClock,
) -> Session raise SessionError {
  let _ = event_state
  Session::build(
    id,
    Some(seed),
    Some(header),
    Restored,
    Some(inherited_event_count),
    projections,
    clock,
  )
}

///|
/// The shared constructor behind `Session::create` and `Session::from_restore`.
/// Source: `index.ts:553` the private constructor.
fn Session::build(
  id : SessionId,
  seed : Array[SessionEvent]?,
  provided_header : SessionHeader?,
  mode : SeedMode,
  supplied_inherited_event_count : SessionLogOffset?,
  projections : Array[&SessionMessageProjection]?,
  clock : SessionClock?,
) -> Session raise SessionError {
  let clock = match clock {
    Some(clock) => clock
    None => default_session_clock
  }
  let log : Array[SessionEvent] = []
  // The manager borrows this exact array, so a later append is visible to it.
  let surface_manager = match projections {
    Some(definitions) => SurfaceManager::new(log, projections=definitions)
    None => SurfaceManager::new(log)
  }
  let is_snapshot = match mode {
    Snapshot => true
    Restored => false
  }
  let restored_header = if is_snapshot {
    None
  } else {
    match provided_header {
      Some(header) => Some(validate_session_header(id, header))
      None => None
    }
  }
  match seed {
    Some(seed) =>
      // Validate the seed to the SAME invariants `append` enforces, so a
      // replay/fork cannot construct a live log that no persistence backend
      // could store: each event's payload must be storable, and `seq` must be
      // contiguous from 0 (the `seq = log.length` contract the whole system
      // relies on).
      for index, source in seed {
        // The seed is a persistence/replay boundary: validate and detach the
        // complete event in one pass.
        let prepared = if is_snapshot { copy_event(source) } else { source }
        if prepared.seq.value != index {
          raise Rejected(
            "seed event at index \{index} has seq \{prepared.seq.value} (expected \{index}); seed must be contiguous from 0",
          )
        }
        let type_name = session_event_data_type(prepared.data)
        match
          validate_session_event_data(
            prepared,
            "seed \{type_name} at index \{index}",
          ) {
          Ok(_) => ()
          Err(error) => raise Rejected(error.message())
        }
        assert_current_llm_shape(prepared, type_name, index)
        // A seed is accepted incrementally through the same transition as a
        // live append and a full-log fold. The candidate is planned before it
        // enters `log`, so a failure cannot partially mutate the surface.
        match surface_manager.validate_next(prepared) {
          Ok(_) => ()
          Err(error) =>
            raise Rejected(
              "invalid seed event at index \{index}: \{error.message()}",
            )
        }
        log.push(prepared)
      }
    None => ()
  }
  let first_live_seq = offset_of(log.length())
  let header = match restored_header {
    Some(header) => header
    None => snapshot_session_header(id, provided_header, clock)
  }
  if header.is_seeded && seed is None {
    raise Rejected("seeded session requires an explicit constructor seed")
  }
  if header.is_seeded && supplied_inherited_event_count is None {
    raise Rejected("seeded session requires an inherited event count")
  }
  let inherited_event_count = match supplied_inherited_event_count {
    Some(count) => count
    None => offset_of(0)
  }
  if !header.is_seeded && inherited_event_count.value != 0 {
    raise Rejected("unseeded session inherited event count must be 0")
  }
  if inherited_event_count.value > log.length() {
    raise Rejected("session inherited event count exceeds its event log")
  }
  // A fork seed built by `build_fork_seed` already carries its inherited
  // marker at the cut (followed by child-owned closers); the constructor must
  // not append a second one, and the count must identify the FINAL such
  // marker.
  let seed_marker = if inherited_event_count.value < log.length() {
    Some(log[inherited_event_count.value])
  } else {
    None
  }
  let marked_seed = match seed_marker {
    Some({ data: SessionEndSeed({ inherited: true, }), .. }) => true
    _ => false
  }
  if is_snapshot &&
    header.is_seeded &&
    inherited_event_count.value != log.length() &&
    !marked_seed {
    raise Rejected(
      "seeded session constructor seed must equal its inherited prefix or mark its inherited cut",
    )
  }
  if marked_seed {
    let mut index = inherited_event_count.value + 1
    while index < log.length() {
      match log[index].data {
        SessionEndSeed({ inherited: true, }) =>
          raise Rejected(
            "session inherited event count must identify the final inherited marker",
          )
        _ => ()
      }
      index = index + 1
    }
  }
  let first_lifecycle_seq = if is_snapshot && header.is_seeded {
    inherited_event_count
  } else {
    first_live_seq
  }
  let session : Session = {
    log,
    surface_manager,
    header,
    inherited_event_count,
    first_live_seq,
    first_lifecycle_seq,
    identity: next_identity(),
    clock,
    header_fold: None,
    header_fold_seq: 0,
    context_fold: None,
    context_fold_seq: 0,
    tool_history_projection: ToolHistoryProjection::new(),
    tool_history_seq: 0,
    derived: [],
    derived_nodes: 0,
    derived_generation: 0,
    batch_publication: None,
  }
  // A fresh seeded child always owns one tagged marker at its inherited cut,
  // even when the copied prefix already ends in an ancestor marker. Restore
  // retains that durable marker and appends only the ordinary resume marker.
  if seed is Some(_) && is_snapshot && session.header.is_seeded && !marked_seed {
    let _ = session.append(SessionEndSeed({ inherited: true, }))
  } else if seed is Some(_) &&
    !(is_snapshot && session.header.is_seeded) &&
    !ends_in_end_seed(log) {
    let _ = session.append(SessionEndSeed({ inherited: false, }))
  }
  session
}

///|
/// Whether a log's last event is an end-seed marker. The TS reads
/// `log.at(-1)?.type`, whose `undefined` for an empty log also fails this test,
/// so an empty log is "not marked" and gets the ordinary marker.
fn ends_in_end_seed(log : Array[SessionEvent]) -> Bool {
  if log.length() == 0 {
    return false
  }
  log[log.length() - 1].data is SessionEndSeed(_)
}

///|
/// Return the immutable event stored at one exact sequence number.
///
/// Deprecated in the TS source; the port keeps it because `forkSeed` and the
/// spec's boundary checks read through it. `None` when the log does not contain
/// that seq.
/// Source: `index.ts:632` `eventAt`.
pub fn Session::event_at(self : Session, at : SessionSeq) -> SessionEvent? {
  if at.value < 0 || at.value >= self.log.length() {
    return None
  }
  Some(self.log[at.value])
}

///|
/// Materialize a snapshot of a half-open event sequence range.
///
/// The TS returns a cached, frozen array and reuses it across reads of the full
/// range. MoonBit cannot freeze, so the port returns a fresh deep-enough copy
/// per call: a held array never grows when the log does, which is the contract
/// the spec's identity assertions protect (`session.spec.ts:1059`), but two
/// reads of the full range are no longer the same object.
/// Source: `index.ts:646` `snapshotEvents`.
pub fn Session::snapshot_events(
  self : Session,
  from? : SessionLogOffset,
  to? : SessionLogOffset,
) -> Array[SessionEvent] {
  let start = match from {
    Some(start) => start.value
    None => 0
  }
  let end = match to {
    Some(end) => end.value
    None => self.log.length()
  }
  let events : Array[SessionEvent] = []
  let mut index = start
  while index < end && index < self.log.length() {
    events.push(self.log[index])
    index = index + 1
  }
  events
}

///|
/// Return this Session's events after its fork-inherited prefix.
/// Source: `index.ts:663` `ownEvents`.
pub fn Session::own_events(self : Session) -> Array[SessionEvent] {
  self.snapshot_events(from=self.inherited_event_count)
}

///|
/// Whether one existing event position is outside the fork-inherited prefix.
/// Source: `index.ts:673` `isOwnSeq`.
pub fn Session::is_own_seq(self : Session, at : SessionSeq) -> Bool {
  at.value >= self.inherited_event_count.value && at.value < self.log.length()
}

///|
/// Append one typed event to the log and synchronously notify observers. The
/// hot path never blocks on I/O — persistence plugins buffer asynchronously.
/// Once the event enters the log, the append is committed: observer failures
/// are contained per listener, so they do not change the return value or
/// prevent later listeners from observing the same accepted event.
///
/// Source: `index.ts:719` `append`. The TS takes the type and the payload as
/// two arguments and derives the surface requirement from a conditional type;
/// the port takes the payload and derives the type name from it, and enforces
/// the same surface rules at validation time through
/// `SurfaceManager::validate_next`.
pub fn Session::append(
  self : Session,
  data : SessionEventData,
  surface_op? : SurfaceOp,
  source_event_seqs? : Array[SessionSeq],
) -> SessionEvent raise SessionError {
  // Membership is checked before anything is snapshotted, matching the TS
  // `append` entry check: a store-owned Session whose announcement has not
  // completed cannot write.
  let entry = self.publication_entry()
  // Detach the caller's payload and surface metadata BEFORE validation, so the
  // value the log validates is the value it keeps: a caller that mutates the
  // container it passed, after `append` returns, cannot reach the committed
  // event. Source: `index.ts:794` `snapshotJsonValue(data)` and `:798`
  // `snapshotJsonValue(surfaceMetadata)`, both feeding the `:810` event.
  let data = copy_event_data(data)
  let source_event_seqs = match source_event_seqs {
    Some(seqs) => Some(seqs.copy())
    None => None
  }
  let event : SessionEvent = {
    seq: seq_of(self.log.length()),
    time: (self.clock)(),
    data,
    ignorable: false,
    surface_op,
    source_event_seqs,
  }
  let type_name = session_event_data_type(event.data)
  match
    validate_session_event_data(
      event,
      "session event \"\{type_name}\" at seq \{event.seq.value}",
    ) {
    Ok(_) => ()
    Err(error) => raise Rejected(error.message())
  }
  self.commit(event, entry)
  event
}

///|
/// Append consecutive events together after validating every candidate and its
/// surface transition. Observers read the complete committed log and the final
/// message surface; a raise leaves both unchanged.
///
/// The batch form is the TS `append(inputs)` overload, including its accepted
/// shapes: an empty batch records nothing, a one-member batch behaves like the
/// single form, and members are positional payloads (`SessionAppendInput`)
/// rather than `[type, data, opts?]` tuples (see the file header).
///
/// Source: `index.ts:759` `append(inputs)` / `:809` `#appendEvents`.
/// @param inputs - payloads and surface intents in commit order.
/// @returns the immutable committed events in the same order.
/// @throws if the Session cannot accept writes, or any candidate or surface
///   transition is invalid; nothing is committed then.
pub fn Session::append_batch(
  self : Session,
  inputs : Array[SessionAppendInput],
) -> Array[SessionEvent] raise SessionError {
  // Membership is checked before anything is snapshotted, matching the TS
  // `append` entry check.
  let entry = self.publication_entry()
  if inputs.length() == 0 {
    return []
  }
  // Detach every payload BEFORE any sequence is assigned, so the values the
  // batch validates are the values it keeps and a caller mutating what it
  // passed cannot reach the committed events. Source: `index.ts:812-817`.
  let snapshots : Array[SessionAppendInput] = []
  for input in inputs {
    snapshots.push(snapshot_append_input(input))
  }
  let start = self.log.length()
  let events : Array[SessionEvent] = []
  for index, snapshot in snapshots {
    let event : SessionEvent = {
      seq: seq_of(start + index),
      time: (self.clock)(),
      data: snapshot.data,
      ignorable: false,
      surface_op: snapshot.surface_op,
      source_event_seqs: snapshot.source_event_seqs,
    }
    let type_name = session_event_data_type(event.data)
    match
      validate_session_event_data(
        event,
        "session event \"\{type_name}\" at seq \{event.seq.value}",
      ) {
      Ok(_) => ()
      Err(error) => raise Rejected(error.message())
    }
    events.push(event)
  }
  // Planning is against the combined committed-plus-candidate window, so a
  // member may replace or reference an earlier member of this batch.
  let accept_surface = match self.surface_manager.prepare_batch(events) {
    Ok(accept) => accept
    Err(error) => raise Rejected(error.message())
  }
  match entry {
    Some(entry) => entry.appending = true
    None => ()
  }
  for event in events {
    self.log.push(event)
  }
  accept_surface()
  match entry {
    Some(entry) =>
      match entry.owner {
        Some(store) => store.publish_batch(entry, events)
        None => ()
      }
    None => ()
  }
  self.batch_publication = None
  match entry {
    Some(entry) => {
      entry.appending = false
      if entry.detach_requested && entry.announcement != Dispatching {
        match entry.owner {
          Some(store) => store.detach_entered(entry)
          None => ()
        }
      }
    }
    None => ()
  }
  events
}

///|
/// Require announced membership for store-owned Sessions and refuse reentrant
/// publication.
/// @returns the current store entry, or `None` for an independent Session.
/// Source: `index.ts:855` `publicationEntry`.
fn Session::publication_entry(
  self : Session,
) -> SessionEntry? raise SessionError {
  match attachments.get(self.identity) {
    Some(Unentered) =>
      raise Rejected(
        "session \"\{self.header.id.value}\" cannot append outside a SessionStore",
      )
    Some(Entered(entry)) => {
      if entry.announcement != Complete {
        raise Rejected(
          "session \"\{self.header.id.value}\" cannot append before session/created completes",
        )
      }
      if entry.appending {
        raise Rejected(
          "session append cannot reenter while another append is being published",
        )
      }
      Some(entry)
    }
    None => None
  }
}

///|
/// Accept one candidate at the next sequence number, enter it into the log,
/// and notify `session/event` observers with per-listener containment.
/// @param event - the candidate built at the current log length.
/// @param entry - the attachment read before the candidate was built.
/// Source: `index.ts:868` `commit`.
fn Session::commit(
  self : Session,
  event : SessionEvent,
  entry : SessionEntry?,
) -> Unit raise SessionError {
  match self.surface_manager.validate_next(event) {
    Ok(_) => ()
    Err(error) => raise Rejected(error.message())
  }
  match entry {
    Some(entry) => entry.appending = true
    None => ()
  }
  self.log.push(event)
  match entry {
    Some(entry) =>
      match entry.owner {
        Some(store) => store.publish_event(entry, event)
        None => ()
      }
    None => ()
  }
  match entry {
    Some(entry) => {
      entry.appending = false
      if entry.detach_requested && entry.announcement != Dispatching {
        match entry.owner {
          Some(store) => store.detach_entered(entry)
          None => ()
        }
      }
    }
    None => ()
  }
}

///|
/// Grammar of one `PluginRecordType`: `plugin:` followed by slash-separated
/// segments of lowercase letters, digits, `.`, `_`, and `-`, each segment
/// starting with a letter or digit. Source: `index.ts:434`
/// `PLUGIN_RECORD_TYPE`.
fn is_plugin_record_type(type_name : String) -> Bool {
  if !type_name.has_prefix("plugin:") {
    return false
  }
  let segments = type_name[7:].split("/").collect()
  if segments.length() == 0 {
    return false
  }
  for segment in segments {
    if segment.length() == 0 || !is_segment_start(segment.get_char(0)) {
      return false
    }
    for char in segment.iter() {
      if !is_segment_char(char) {
        return false
      }
    }
  }
  true
}

///|
/// Whether a character can start one plugin-record segment: a lowercase
/// letter or a digit.
fn is_segment_start(char : Char?) -> Bool {
  match char {
    Some(char) => (char >= 'a' && char <= 'z') || (char >= '0' && char <= '9')
    None => false
  }
}

///|
/// Whether a character can appear in one plugin-record segment: lowercase
/// letters, digits, `.`, `_`, and `-`.
fn is_segment_char(char : Char) -> Bool {
  (char >= 'a' && char <= 'z') ||
  (char >= '0' && char <= '9') ||
  char == '.' ||
  char == '_' ||
  char == '-'
}

///|
/// Append one experimental plugin record: an event marked `ignorable` whose
/// type follows the `plugin:` record grammar, outside `SessionEventMap`. The
/// plugin record catalog lists it separately from released event schemas. A
/// reader that does not recognize the type retains and skips the record,
/// which never enters the model-visible surface, and fork and resume carry it
/// with the rest of the log.
///
/// @param session - the Session whose log receives the record.
/// @param type_name - declared record name: `plugin:` followed by
///   slash-separated segments of lowercase letters, digits, `.`, `_`, and
///   `-`, each starting with a letter or digit.
/// @param data - JSON payload, snapshotted before it enters the log.
/// @returns the sequence number of the committed record.
/// @throws when `type` is outside that grammar or the call reenters another
///   append's publication; a rejected record does not change the log.
/// Source: `index.ts:496` `appendPluginRecord`. The typed-payload half of
/// upstream's signature (the `PluginRecordMap[K]` generic) has no port; see
/// the file header.
pub fn append_plugin_record(
  session : Session,
  type_name : String,
  data : Json,
) -> SessionSeq raise SessionError {
  session.append_record(type_name, data)
}

///|
/// Commit one plugin record; `append_plugin_record` is the only caller.
/// @param type_name - record type, checked against the plugin record grammar.
/// @param data - JSON payload, snapshotted before it enters the log.
/// @returns the record's sequence number.
/// Source: `index.ts:842` `#appendRecord`.
fn Session::append_record(
  self : Session,
  type_name : String,
  data : Json,
) -> SessionSeq raise SessionError {
  // Membership is required before the record grammar or payload is inspected:
  // a disabled write rejects the same way an event append does.
  let entry = self.publication_entry()
  if !is_plugin_record_type(type_name) {
    raise Rejected(
      "plugin record type \"\{type_name}\" must be \"plugin:\" followed by lowercase slash-separated segments",
    )
  }
  // Plugin payloads are the one caller-supplied JSON this module stores, so
  // this is where the upstream lossless-JSON rule bites: a value JSON cannot
  // preserve (a non-finite number) is refused instead of being stored as an
  // approximation.
  let data_snapshot = match @util.snapshot_json_value(data) {
    Some(value) => value
    None =>
      raise Rejected(
        "plugin record \"\{type_name}\" carries non-JSON-serializable data",
      )
  }
  let record : SessionEvent = {
    seq: seq_of(self.log.length()),
    time: (self.clock)(),
    data: Extension(type_name, data_snapshot),
    ignorable: true,
    surface_op: None,
    source_event_seqs: None,
  }
  self.commit(record, entry)
  record.seq
}

///|
/// Read one committed event as a plugin record. The V3-to-V4 format edge also
/// renames each unknown ignorable V3 event into the `plugin:` namespace, so an
/// owner names its records under its own package name and validates `data`.
/// @param event - any committed Session event, live or restored.
/// @returns the record, or `None` when the event is not an ignorable event
///   whose type follows the plugin record grammar.
/// Source: `index.ts:517` `pluginRecordOf`.
pub fn plugin_record_of(event : SessionEvent) -> PluginRecord? {
  if !event.ignorable {
    return None
  }
  let type_name = event.event_type()
  if !is_plugin_record_type(type_name) {
    return None
  }
  match event.data {
    Extension(_, data) =>
      Some({ record_type: type_name, seq: event.seq, time: event.time, data, })
    // A typed payload with a `plugin:` type name cannot occur (the grammar
    // excludes every known core type), but the guard keeps the mapping total.
    _ => None
  }
}

///|
/// The `EpochHeader` in force after the log's last header event — the header
/// the NEXT request will be compared against — or `None` before the first
/// `request/header` snapshot. Each header event is folded once, when first
/// seen, so a per-step read costs O(new events).
/// Source: `index.ts:785` `requestHeader`.
pub fn Session::request_header(self : Session) -> EpochHeader? {
  if self.header_fold_seq < self.log.length() {
    let tail = array_tail(self.log, self.header_fold_seq)
    let from = self.header_fold
    let folded = fold_request_header(tail, from?)
    self.header_fold = folded
    self.header_fold_seq = self.log.length()
  }
  self.header_fold
}

///|
/// The latest resolved route metadata, or `None` before the first
/// `request/context` event. Each event is folded once.
/// Source: `index.ts:806` `requestContext`.
pub fn Session::request_context(self : Session) -> RequestContext? {
  if self.context_fold_seq < self.log.length() {
    let mut index = self.context_fold_seq
    while index < self.log.length() {
      match self.log[index].data {
        RequestContextRecord(context) => self.context_fold = Some(context)
        _ => ()
      }
      index = index + 1
    }
    self.context_fold_seq = self.log.length()
  }
  self.context_fold
}

///|
/// Fold unseen committed events into capability-independent tool history.
/// Initial access reconstructs inherited history; later reads consume only
/// new events.
/// @returns an immutable snapshot for LLM request projection, including
///   historical addition definitions.
/// Source: `index.ts:955` `toolHistory`.
pub fn Session::tool_history(
  self : Session,
) -> @llm.ToolHistory raise SessionError {
  // A raising `apply` leaves `tool_history_seq` before the failed event, and
  // both raising branches (missing addition definitions) validate before
  // mutating, so a retried call re-applies the same event safely.
  let mut index = self.tool_history_seq
  while index < self.log.length() {
    self.tool_history_projection.apply(self.log[index])
    index = index + 1
  }
  self.tool_history_seq = self.log.length()
  self.tool_history_projection.snapshot()
}

///|
/// Derive the LLM message history by walking the ordered sequences of
/// message-producing events maintained by the surface. The surface is the
/// single source of derived history: every message-producing append records its
/// marker, so a raw event with no marker (a chunk, a turn boundary) is
/// correctly absent, and a compaction `replace` deletes the shadowed nodes from
/// the derivation.
///
/// CACHED: pure tail growth costs O(new nodes); a replacement or a message
/// projection rebuilds. The returned array is a fresh snapshot per call — later
/// appends never grow an array a caller already holds — while the `Message`
/// values in it are shared.
/// Source: `index.ts:1023` `deriveMessages`.
pub fn Session::derive_messages(
  self : Session,
) -> Array[@llm.Message] raise SessionError {
  let nodes = match self.surface_manager.nodes() {
    Ok(nodes) => nodes
    Err(error) => raise Rejected(error.message())
  }
  let generation = match self.surface_manager.content_generation() {
    Ok(generation) => generation
    Err(error) => raise Rejected(error.message())
  }
  if generation != self.derived_generation {
    self.derived = []
    self.derived_nodes = 0
    self.derived_generation = generation
  }
  let mut index = self.derived_nodes
  while index < nodes.length() {
    let seq = nodes[index]
    // Surface sequences are built from this log — seq is always a valid index
    // by construction.
    let projected = match
      self.surface_manager.derive_event_message(self.log[seq.value]) {
      Ok(projected) => projected
      Err(error) => raise Rejected(error.message())
    }
    // A surface node is one of the four message-producing types, but an
    // empty-content assistant/message (a max-tokens step that hosts only usage)
    // derives to None and must not enter the transcript.
    match projected {
      Some(message) => self.derived.push(message)
      None => ()
    }
    index = index + 1
  }
  self.derived_nodes = nodes.length()
  self.derived.copy()
}

///|
/// Project one event with all committed message projections applied. The
/// original durable event remains unchanged.
/// Source: `index.ts:870` `deriveEventMessage`.
pub fn Session::derive_event_message(
  self : Session,
  event : SessionEvent,
) -> @llm.Message? raise SessionError {
  match self.surface_manager.derive_event_message(event) {
    Ok(projected) => projected
    Err(error) => raise Rejected(error.message())
  }
}

///|
/// The elements of an array from one index to the end.
fn[T] array_tail(values : Array[T], from : Int) -> Array[T] {
  let tail : Array[T] = []
  let mut index = from
  while index < values.length() {
    tail.push(values[index])
    index = index + 1
  }
  tail
}

///|
/// A fork source: either the live session object or its live store id.
/// Source: `index.ts:876` `SessionForkSource`. The TS union discriminates on
/// `typeof source === 'string'`; the port names the two arms.
pub(all) enum SessionForkSource {
  /// A session object that must be the store's live instance.
  Live(Session)
  /// A live store id.
  Id(SessionId)
}

///|
/// The creation-announcement lifecycle of one store entry.
/// Source: `index.ts:423` `announcement`. `Pending` admits `announce`;
/// `Complete` is the only state in which appends are admitted; `Failed` leaves
/// writes disabled and cannot be retried.
priv enum AnnouncementState {
  Pending
  Dispatching
  Complete
  Failed
} derive(Eq)

///|
/// All mutable lifecycle state for one exact store entry.
/// Source: `index.ts:423` `SessionEntry`.
priv struct SessionEntry {
  /// The store key this entry was entered under.
  id : SessionId
  /// The live session object.
  session : Session
  /// The owning store, needed by an append that must publish or detach.
  owner : SessionStore?
  /// The creation-announcement lifecycle, replacing the baseline
  /// `announced`/`announcing` pair.
  mut announcement : AnnouncementState
  /// Whether an append publication is currently unwinding.
  mut appending : Bool
  /// Whether a detach was requested while a dispatch was open.
  mut detach_requested : Bool
}

///|
/// The store attachment of one Session object, keyed by `Session::identity`.
/// Source: `index.ts:436` `attachments`: `WeakMap<Session, SessionEntry | null>`.
priv enum SessionAttachment {
  /// Store-owned but not currently entered: marked by `prepare` and restored
  /// by `detach`. Writes are refused.
  Unentered
  /// Entered under one store entry.
  Entered(SessionEntry)
}

///|
/// The one-shot capability returned by `SessionStore::enter`.
///
/// TS closes over a local `entered` flag; the port needs the flag to outlive
/// the call, so it lives in this token.
/// Source: `index.ts:1089` the `detach` closure.
priv struct DetachToken {
  /// Whether the capability is still armed.
  mut entered : Bool
  /// The entry this capability removes.
  entry : SessionEntry
}

///|
/// One authenticated session-lifecycle listener set.
///
/// The TS listener signatures are Cordis's; the port declares them as MoonBit
/// function values with the same arity and the same containment contract.
/// A `session/created` listener raises to veto publication; the others are
/// contained.
/// Source: `index.ts:33-83` the `Events` declaration.
pub type SessionCreatedListener = (Session) -> Unit raise SessionError

///|
/// A post-commit append observer. Source: `index.ts:72` `session/event`.
pub type SessionEventListener = (Session, SessionEvent) -> Unit raise SessionError

///|
/// A paired teardown observer. Source: `index.ts:60` `session/disposed`.
pub type SessionDisposedListener = (Session) -> Unit raise SessionError

///|
/// A durability checkpoint participant. Source: `index.ts:81` `session/flush`.
pub type SessionFlushListener = (Session) -> Unit raise SessionError

///|
/// Module-private store attachment for the append path, keyed by
/// `Session::identity`.
///
/// TS keys a `WeakMap` by the session object, so an entry dies with the last
/// reference to its session. The port keys a `Map` by the minted identity and
/// overwrites the cell with `Unentered` on every detach path
/// (`SessionStore::detach_entered` is the only entry-point writer), which is
/// the leak-free half of that: a detached session holds no entry. The residual
/// difference is a session that is never detached — the store retains it, where
/// the `WeakMap` would not — so a host that creates sessions without an owning
/// lifecycle must dispose them.
/// Source: `index.ts:436` `attachments`.
let attachments : Map[Int, SessionAttachment] = Map([])

///|
/// In-memory session store.
///
/// Persistence is intentionally not implemented here — the agent lifecycle
/// attaches a session-log writer to each published session; a session published
/// outside that lifecycle persists nothing.
/// Source: `index.ts:908` `SessionStore`.
pub(all) struct SessionStore {
  /// Live entries by session id, in creation order.
  priv store : Map[SessionId, SessionEntry]
  /// The id-minting counter for `session-<n>`.
  priv mut counter : Int
  /// Borrowed definitions for detached replay; live until unregistered.
  priv projections : Array[&SessionMessageProjection]
  /// Creation listeners, in registration order.
  priv created_listeners : Array[SessionCreatedListener]
  /// Append listeners, in registration order.
  priv event_listeners : Array[SessionEventListener]
  /// Disposal listeners, in registration order.
  priv disposed_listeners : Array[SessionDisposedListener]
  /// Flush listeners, in registration order.
  priv flush_listeners : Array[SessionFlushListener]
  /// Injected clock for minted ids and created sessions.
  priv clock : SessionClock
  /// Where contained listener failures are reported.
  priv mut warning_sink : (String) -> Unit
}

///|
/// An empty store reading the host clock.
/// Source: `index.ts:935` `constructor`, minus the Cordis service and typert
/// registration (see the file header).
pub fn SessionStore::new(clock? : SessionClock) -> SessionStore {
  {
    store: Map([]),
    counter: 0,
    projections: [],
    created_listeners: [],
    event_listeners: [],
    disposed_listeners: [],
    flush_listeners: [],
    clock: match clock {
      Some(clock) => clock
      None => default_session_clock
    },
    warning_sink: fn(_message) { () },
  }
}

///|
/// Borrowed definitions for detached replay.
/// Source: `index.ts:914` `get messageProjections`.
pub fn SessionStore::message_projections(
  self : SessionStore,
) -> Array[&SessionMessageProjection] {
  self.projections
}

///|
/// Where contained listener failures are reported. The port's stand-in for
/// `ctx.logger.warn` (see the file header); the default sink discards.
pub fn SessionStore::set_warning_sink(
  self : SessionStore,
  sink : (String) -> Unit,
) -> Unit {
  self.warning_sink = sink
}

///|
/// Register one creation listener. It runs during `announce`, and a raise vetoes
/// publication.
/// Source: `index.ts:50` `session/created`.
pub fn SessionStore::on_created(
  self : SessionStore,
  listener : SessionCreatedListener,
) -> Unit {
  self.created_listeners.push(listener)
}

///|
/// Register one post-commit append listener.
/// Source: `index.ts:72` `session/event`.
pub fn SessionStore::on_event(
  self : SessionStore,
  listener : SessionEventListener,
) -> Unit {
  self.event_listeners.push(listener)
}

///|
/// Register one teardown listener.
/// Source: `index.ts:60` `session/disposed`.
pub fn SessionStore::on_disposed(
  self : SessionStore,
  listener : SessionDisposedListener,
) -> Unit {
  self.disposed_listeners.push(listener)
}

///|
/// Register one durability-checkpoint participant.
/// Source: `index.ts:81` `session/flush`.
pub fn SessionStore::on_flush(
  self : SessionStore,
  listener : SessionFlushListener,
) -> Unit {
  self.flush_listeners.push(listener)
}

///|
/// Register one event interpreter for live creation, restore, and fork.
/// Returns the disposer; disposing it makes sessions that used the definition
/// refuse further derivation.
///
/// Source: `index.ts:925` `registerMessageProjection`. The TS registration is
/// scoped to a fiber and returns a promise-returning disposer; the port returns
/// a plain one. The definition array is the SAME array every session built by
/// this store borrows, so a disposal is visible to all of them — which is what
/// `assert_projections` detects.
pub fn SessionStore::register_message_projection(
  self : SessionStore,
  projection : &SessionMessageProjection,
) -> (() -> Unit) raise SessionError {
  let type_name = projection.event_type()
  for item in self.projections {
    if item.event_type() == type_name {
      raise Rejected(
        "session message projection \"\{type_name}\" is already registered",
      )
    }
  }
  self.projections.push(projection)
  fn() {
    let mut index = 0
    let mut found = -1
    while index < self.projections.length() {
      if self.projections[index].event_type() == type_name {
        found = index
        break
      }
      index = index + 1
    }
    if found >= 0 {
      let _ = self.projections.remove(found)
    }
  }
}

///|
/// Create a session owned by this store. `options` seeds the session with a
/// copy of those events (replay/fork) and/or attaches creation metadata.
///
/// For an agent whose session must be torn down IN ORDER with its loop, use
/// `prepare` + `enter` + `announce` instead.
/// Source: `index.ts:969` `create`.
pub fn SessionStore::create(
  self : SessionStore,
  id? : SessionId,
  options? : PrepareSessionOptions,
) -> Session raise SessionError {
  let session = self.prepare(id?, options?)
  let detach = self.enter(session)
  // Yield the detach BEFORE announcing so a raising `session/created` listener
  // rolls the attach back instead of leaking the store entry and its
  // publication hooks.
  errdefer detach()
  self.announce(session)
  session
}

///|
/// Build a session WITHOUT entering it into the store. It becomes store-owned
/// and read-only: appends reject until `enter` + `announce` complete. Pairs
/// with `enter` + `announce` so a caller that owns a composite lifecycle folds
/// the session setup into one ordered chain.
/// Source: `index.ts:1001` `prepare`.
pub fn SessionStore::prepare(
  self : SessionStore,
  id? : SessionId,
  options? : PrepareSessionOptions,
) -> Session raise SessionError {
  let session_id = match id {
    Some(id) => id
    None => self.mint_id()
  }
  match self.store.get(session_id) {
    Some(_) => raise Rejected("session \"\{session_id.value}\" already exists")
    None => ()
  }
  let session = match options {
    Some(Restored(restored)) =>
      Session::from_restore(
        session_id,
        restored.seed,
        restored.meta,
        restored.inherited_event_count,
        restored.event_state,
        projections=self.projections,
        clock=self.clock,
      )
    Some(Created(created)) => self.build_created(session_id, created)
    None => self.build_created(session_id, default_create_options())
  }
  // Store-owned but not entered: `Unentered` refuses writes until `enter` and a
  // completed announcement. Source: `index.ts:1168` / `:1200`
  // `attachments.set(session, null)`.
  attachments.set(session.identity, Unentered)
  session
}

///|
/// Mint the next unused `session-<n>` id.
/// Source: `index.ts:1004` the `do ... while` mint loop.
fn SessionStore::mint_id(self : SessionStore) -> SessionId {
  let mut candidate = session_id("")
  let mut minted = false
  while !minted {
    self.counter = self.counter + 1
    candidate = session_id("session-\{self.counter}")
    match self.store.get(candidate) {
      Some(_) => ()
      None => minted = true
    }
  }
  candidate
}

///|
/// The absent creation options of a bare `create()`.
fn default_create_options() -> CreateSessionOptions {
  { seed: None, inherited_event_count: None, meta: None, }
}

///|
/// Build one unseeded/replayed session from creation options and metadata.
/// Source: `index.ts:1030-1043`.
fn SessionStore::build_created(
  self : SessionStore,
  session_id : SessionId,
  options : CreateSessionOptions,
) -> Session raise SessionError {
  let header = match options.meta {
    Some(meta) => build_session_header(session_id, meta~, clock=self.clock)
    None => build_session_header(session_id, clock=self.clock)
  }
  let seed = options.seed
  let inherited_event_count = options.inherited_event_count
  Session::create(
    session_id,
    seed?,
    header~,
    inherited_event_count?,
    projections=self.projections,
    clock=self.clock,
  )
}

///|
/// Enter a `prepare`d (or independent) session into the store: install the
/// append publication hooks and add it to the store. Writes remain disabled
/// until `announce` completes. Returns the DETACH capability. Does NOT emit
/// `session/created` — the caller yields this capability and THEN calls
/// `announce`, so a raising creation listener rolls the attach back instead of
/// leaking it.
///
/// Re-checks the id for a duplicate: `prepare` and `enter` are public
/// primitives and a caller may interleave arbitrary work between them, so a
/// stale prepared session must NOT overwrite a live store entry of the same id.
/// Source: `index.ts:1068` `enter`. The TS `scopeTarget(session, scopeOf(...))`
/// carrier is dropped with scope (see the file header).
pub fn SessionStore::enter(
  self : SessionStore,
  session : Session,
) -> (() -> Unit) raise SessionError {
  let id = session.header.id
  match self.store.get(id) {
    Some(_) => raise Rejected("session \"\{id.value}\" already exists")
    None => ()
  }
  // An `Unentered` cell belongs to this store's `prepare`; an absent key is an
  // independent Session. Only a live entry refuses re-entry.
  match attachments.get(session.identity) {
    Some(Entered(_)) =>
      raise Rejected("session \"\{id.value}\" is already attached to a store")
    _ => ()
  }
  let entry : SessionEntry = {
    id,
    session,
    owner: Some(self),
    announcement: Pending,
    appending: false,
    detach_requested: false,
  }
  self.store.set(id, entry)
  attachments.set(session.identity, Entered(entry))
  let token : DetachToken = { entered: true, entry, }
  fn() { self.release(token) }
}

///|
/// The detach capability's body.
/// Source: `index.ts:1089` the `detach` closure. A lifecycle listener may own
/// the advanced capability, so the entry and its hooks stay live until a
/// synchronous creation or append publication unwinds.
fn SessionStore::release(self : SessionStore, token : DetachToken) -> Unit {
  if !token.entered {
    return
  }
  token.entered = false
  let entry = token.entry
  if entry.announcement == Dispatching || entry.appending {
    entry.detach_requested = true
    return
  }
  self.detach_entered(entry)
}

///|
/// Remove one exact entered session and emit its paired disposal when its
/// announcement began.
/// Source: `index.ts:1105` `detachEntered`.
fn SessionStore::detach_entered(
  self : SessionStore,
  entry : SessionEntry,
) -> Unit {
  entry.detach_requested = false
  // A stale capability cannot remove observers or storage belonging to a later
  // same-id lifecycle.
  match self.store.get(entry.id) {
    Some(live) => if live.session.identity != entry.session.identity { return }
    None => return
  }
  self.store.remove(entry.id)
  // The Session stays store-owned and read-only rather than becoming
  // independent. Source: `index.ts:1273` `attachments.set(entry.session, null)`.
  attachments.set(entry.session.identity, Unentered)
  if entry.announcement != Pending {
    self.emit_disposed(entry)
  }
}

///|
/// Emit `session/created` exactly once for an entered session. The Session
/// stays read-only throughout dispatch; successful completion enables appends,
/// and a failed announcement leaves writes disabled with no retry.
/// Source: `index.ts:1123` `announce`. A raising listener propagates and vetoes
/// publication; the paired disposal then comes from the caller's detach.
pub fn SessionStore::announce(
  self : SessionStore,
  session : Session,
) -> Unit raise SessionError {
  let entry = self.live_entry_for(session)
  if entry.announcement != Pending {
    raise Rejected("session \"\{entry.id.value}\" was already announced")
  }
  // Mark before emit: a later listener may throw, and rollback must still pair
  // that partial creation with disposal. A listener cannot recursively create a
  // second lifecycle edge either.
  entry.announcement = Dispatching
  let callbacks = self.created_listeners.copy()
  let mut failure : SessionError? = None
  try {
    for callback in callbacks {
      callback(session)
    }
  } catch {
    error => failure = Some(error)
  }
  match failure {
    None => entry.announcement = Complete
    Some(_) => entry.announcement = Failed
  }
  if entry.detach_requested {
    self.detach_entered(entry)
  }
  match failure {
    Some(error) => raise error
    None => ()
  }
}

///|
/// The warning text for one contained listener failure.
/// Source: `index.ts:414` / `:417` — the TS `ctx.logger.warn` format, with the
/// JS `String(error)` "Error: " prefix dropped (see the file header).
fn warning_for(entry : SessionEntry, name : String, message : String) -> String {
  "session \"\{entry.id.value}\": \{name} listener threw: \{message}"
}

///|
/// Publish one committed append to the store's append listeners, with
/// per-listener containment.
/// Source: `index.ts:403` `invokeContainedSessionObservers` on the
/// `session/event` feed.
fn SessionStore::publish_event(
  self : SessionStore,
  entry : SessionEntry,
  event : SessionEvent,
) -> Unit {
  // Snapshot the listeners before dispatch so one registered during this
  // publication does not see it.
  let callbacks = self.event_listeners.copy()
  for callback in callbacks {
    callback(entry.session, event) catch {
      error =>
        (self.warning_sink)(
          warning_for(entry, "session/event", error.message()),
        )
    }
  }
}

///|
/// Publish one committed batch to the store's append listeners with ONE
/// listener snapshot for the whole batch, and per-listener containment.
/// Source: `index.ts:594-607` `#appendEvents` — every member's callback list is
/// collected before the log changes, so a listener registered while member 0
/// publishes does not receive member 1. The current member is exposed through
/// `Session::current_batch_publication` while its listeners run.
fn SessionStore::publish_batch(
  self : SessionStore,
  entry : SessionEntry,
  events : Array[SessionEvent],
) -> Unit {
  let callbacks = self.event_listeners.copy()
  for event in events {
    entry.session.batch_publication = Some(event)
    for callback in callbacks {
      callback(entry.session, event) catch {
        error =>
          (self.warning_sink)(
            warning_for(entry, "session/event", error.message()),
          )
      }
    }
  }
}

///|
/// Emit the paired teardown notification with per-listener containment.
/// Source: `index.ts:1154` `emitDisposed`.
fn SessionStore::emit_disposed(
  self : SessionStore,
  entry : SessionEntry,
) -> Unit {
  let callbacks = self.disposed_listeners.copy()
  for callback in callbacks {
    callback(entry.session) catch {
      error =>
        (self.warning_sink)(
          warning_for(entry, "session/disposed", error.message()),
        )
    }
  }
}

///|
/// Dispatch the durability checkpoint for `session`, with the listeners
/// registered on this store.
///
/// THE flush entry point: the store owns the session identity, so callers
/// (a per-request barrier, an idle checkpoint, teardown drains) must come
/// through here rather than reaching a listener directly — one owner, one
/// spelling.
/// Source: `index.ts:1177` `flush`. See the file header for the
/// `Promise.allSettled` degradation.
/// @returns whether at least one durability listener participated, after every
///   listener has run.
/// @throws the first registered listener failure, after the last listener ran.
pub fn SessionStore::flush(
  self : SessionStore,
  session : Session,
) -> Bool raise SessionError {
  let _ = self.live_entry_for(session)
  let callbacks = self.flush_listeners.copy()
  let mut failure : SessionError? = None
  for callback in callbacks {
    callback(session) catch {
      error =>
        match failure {
          None => failure = Some(error)
          Some(_) => ()
        }
    }
  }
  match failure {
    Some(error) => raise error
    None => ()
  }
  callbacks.length() > 0
}

///|
/// Return the exact live entry; a detached, prepared, or independent object
/// rejects.
/// Source: `index.ts:1197` `liveEntryFor`.
fn SessionStore::live_entry_for(
  self : SessionStore,
  session : Session,
) -> SessionEntry raise SessionError {
  let entry = match attachments.get(session.identity) {
    Some(Entered(entry)) => entry
    _ =>
      raise Rejected(
        "session \"\{session.header.id.value}\" is not live in this store",
      )
  }
  match self.store.get(entry.id) {
    Some(live) =>
      if live.session.identity == session.identity {
        entry
      } else {
        raise Rejected(
          "session \"\{session.header.id.value}\" is not live in this store",
        )
      }
    None =>
      raise Rejected(
        "session \"\{session.header.id.value}\" is not live in this store",
      )
  }
}

///|
/// Look up a live session.
/// Source: `index.ts:1210` `get`.
pub fn SessionStore::get(self : SessionStore, id : SessionId) -> Session? {
  match self.store.get(id) {
    Some(entry) => Some(entry.session)
    None => None
  }
}

///|
/// All live sessions, in creation order.
/// Source: `index.ts:1218` `list`.
pub fn SessionStore::list(self : SessionStore) -> Array[Session] {
  let sessions : Array[Session] = []
  for entry in self.store.values() {
    sessions.push(entry.session)
  }
  sessions
}

///|
/// Create an independent live session from an exact prefix of a live source.
/// `boundary` is an inclusive source event seq; omitted means the source's
/// current last event. An open tail receives synthetic tool results and
/// step/turn closers with the forked cause. Closed steps and turns remain
/// unchanged, including any failed tool calls already missing results.
/// `inherited_eventCount` counts only copied source events, excluding these
/// closers. An ordinary fork records no `parent_session`: that field is only
/// the direct creator of a subagent Session.
/// Source: `index.ts:1386` `fork`.
pub fn SessionStore::fork(
  self : SessionStore,
  source : SessionForkSource,
  boundary? : SessionSeq,
  child_session_id? : SessionId,
) -> Session raise SessionError {
  match child_session_id {
    Some(child_id) =>
      match self.get(child_id) {
        Some(_) =>
          raise SessionForkError(
            "session \"\{child_id.value}\" already exists",
            SessionAlreadyExists,
          )
        None => ()
      }
    None => ()
  }
  let live_source = self.resolve_fork_source(source)
  // Source: the deprecated `snapshotEvents` read the TS routes through here.
  let events = live_source.snapshot_events()
  let resolved = fork_boundary(live_source.header.id, events, boundary)
  let (seed, inherited_count) = match resolved {
    None => ([], 0)
    Some(boundary) => (build_fork_seed(events, boundary), boundary.value + 1)
  }
  let meta : SessionMetaOptions = {
    cwd: live_source.header.cwd,
    // An ordinary fork is independent: lineage is carried by the inherited
    // event prefix, not by `parent_session`, which only names a subagent's
    // direct creator. Source: `index.ts:1414`.
    parent_session: None,
    created_at: None,
    is_seeded: Some(true),
    origin: None,
    delegation_depth: None,
    agent_preset: None,
  }
  let id = child_session_id
  self.create(
    id?,
    options=Created({
      seed: Some(seed),
      inherited_event_count: Some(offset_of(inherited_count)),
      meta: Some(meta),
    }),
  )
}

///|
/// Resolve the requested fork boundary to an existing contiguous source seq,
/// rejecting one outside the log. `None` (an empty source log, or an omitted
/// boundary over one) inherits an empty prefix.
/// Source: `index.ts:1414` `_forkBoundary`. The TS safe-integer guard on
/// `boundary` is unrepresentable — a `SessionSeq` is minted by
/// `session_seq`, which rejects a negative or fractional input — so only the
/// range check remains.
fn fork_boundary(
  session_id : SessionId,
  events : Array[SessionEvent],
  requested_boundary : SessionSeq?,
) -> SessionSeq? raise SessionError {
  let last_event = if events.length() == 0 {
    None
  } else {
    Some(events[events.length() - 1])
  }
  let boundary = match requested_boundary {
    Some(boundary) => boundary
    None =>
      match last_event {
        None => return None
        Some(last) => last.seq
      }
  }
  if boundary.value >= events.length() {
    let last_seq = match last_event {
      Some(last) => last.seq.value.to_string()
      None => "none"
    }
    raise SessionForkError(
      "fork boundary \{boundary.value} does not exist in session \"\{session_id.value}\" (last seq: \{last_seq})",
      InvalidBoundary,
    )
  }
  let boundary_event = events[boundary.value]
  if boundary_event.seq.value != boundary.value {
    raise SessionForkError(
      "fork boundary \{boundary.value} does not match a contiguous event seq in session \"\{session_id.value}\"",
      InvalidBoundary,
    )
  }
  Some(boundary)
}

///|
/// Resolve one fork source to a session that is the store's live instance.
/// Source: `index.ts:1299` `_resolveForkSource`.
fn SessionStore::resolve_fork_source(
  self : SessionStore,
  source : SessionForkSource,
) -> Session raise SessionError {
  match source {
    Id(id) =>
      match self.get(id) {
        Some(session) => session
        None =>
          raise SessionForkError(
            "session \"\{id.value}\" not found",
            SessionNotFound,
          )
      }
    Live(session) =>
      match self.get(session.header.id) {
        None =>
          raise SessionForkError(
            "session \"\{session.header.id.value}\" not found",
            SessionNotFound,
          )
        Some(live) =>
          if live.identity != session.identity {
            raise SessionForkError(
              "session \"\{session.header.id.value}\" is not the live store instance",
              SessionNotLive,
            )
          } else {
            session
          }
      }
  }
}
