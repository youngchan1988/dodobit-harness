// Session log vocabulary: log positions, storage header, event family, and the
// surface-placement metadata every message-producing event carries.
//
// Ported from deepseek-harness `packages/core/session/src/types.ts` (500 lines).
//
// The three branded types use the shared `@util.Branded` / `@util.BrandedNumber`
// primitive the base-types stage landed, exactly as the TS module uses
// `brandString` / `brandNumber` from `@deepseek-ai/dsh-brand`. Each owning
// package supplies its own zero-size tag, so a session id cannot be passed where
// a tool-call id is expected and a sequence number cannot be passed as a log
// offset.
//
// Deviations from the TS source, all deliberate:
// - `SessionSeq` / `SessionLogOffset` keep the TS constructor's validation: the
//   TS functions throw a `TypeError` for a value that is not a non-negative safe
//   integer, which the port returns as `Err` with the identical message.
//   `SessionId` performs no validation, matching `types.ts:26`.
// - The TS integer domain has `-0` and non-integers; MoonBit `Int` has neither.
//   `Number.isSafeInteger` and the `Object.is(value, -0)` rejection therefore
//   have no counterpart: the port's constructors reject negative values only.
// - `SessionEventMap` is merge-extensible in TS (plugins declare their own
//   `type` keys through module augmentation). A MoonBit enum is closed, so the
//   thirteen declared members become typed variants and every other type name
//   becomes `SessionEventData::Extension`, which carries the raw type name and
//   an opaque JSON payload. That variant is also what makes the persistence read
//   path's `ignorable` escape hatch expressible — see `known_event_types.mbt`.
// - TS builds `SessionEvent` as a mapped type over `SessionEventMap` so that
//   `switch (event.type)` narrows `event.data` and so that `surfaceOp` /
//   `sourceEventSeqs` exist only on `SurfaceEventType` variants. The port gets
//   the first from the payload enum and the second from the same `SessionEvent`
//   record for every type, with the type-level restriction moved into
//   `surface.mbt`'s validator (`surface_op_of`), which is where the TS
//   restriction is enforced at runtime too.
// - The `declare module '@deepseek-ai/dsh-typert-protocol'` augmentation has no
//   runtime counterpart; it becomes `SessionNotFoundDetail`, a plain record.
// - TS spells four flags `?: true` — "absent, or exactly `true`": `ignorable`,
//   `interrupted`, `starts_series`, `inherited`. Each is a `Bool` here, with
//   `false` read as the absent case. This is an exact encoding rather than a
//   superset: the TS type admits only two states, and `false` is not one of
//   them, so {`false`, `true`} maps one-to-one onto {absent, `true`} and no
//   accepted value is lost or invented. The convention is "absent means
//   `false`", and `true` is the only present value any writer may set.
// - `EpochHeader` cannot derive `Eq` or `Debug`: `@llm.ToolSchema` carries a raw
//   `Json` and the header comparison the TS performs is a JSON-text comparison,
//   not the structural equality `derive` would emit. Both are written out by
//   hand below. `SessionEventData` and `ToolResultData` carry a raw
//   `@util.JsonValue` for the same reason, so their `Debug` is hand-written too.
//
// Deviations introduced by the 0.2.1-rc.2 sync, all deliberate:
// - `EpochHeader.system` is retired upstream as `system?: never`
//   (`types.ts:248`): a field whose only admitted value is ABSENT. A closed
//   struct without the field admits exactly the same values, so the retirement
//   is a compile-time fact here and the seed boundary's "must omit
//   header.system" rejection (`canonical-envelopes.spec.ts:71`) has no typed
//   counterpart — a raw JSON header carrying the key cannot be constructed.
// - `PluginRecordMap` is upstream's merge-extensible payload interface: packages
//   augment it with their `plugin:` record names and the writer types the
//   payload as `PluginRecordMap[K]`. Module augmentation has no MoonBit
//   counterpart, so the port declares no per-name payload types at all: every
//   record payload is `Json`, and the owner validates what it reads back —
//   which is upstream's own rule ("Stored records still require owner
//   validation", `types.ts` `PluginRecord`). The type-test half of
//   `plugin-records.type-test.ts` therefore has no runtime cases and is
//   declared in the test-file header.
// - `SessionEventData::DeveloperMessage` closes the new
//   `'developer/message': { turn, step, message, headerSeq? }` map member. Its
//   `header_seq` is a typed `SessionSeq?`; the TS "required exactly when
//   additions are present" rule is value-level and lives in `surface.mbt`'s
//   `validate_session_event_data`, next to the TS check.
// - `SESSION_FORMAT_VERSION` is 4. The new bump rule (reader-compatibility
//   review, `types.ts:75-88`) is summarized at the constant.

///|
/// Identifies one session in the store (and its persistence artifacts).
/// Source: `types.ts:19` `SessionId` — branded through the shared primitive, so
/// two session ids are interchangeable only with each other.
pub(all) enum SessionIdTag {
  SessionIdTag
} derive(Eq, Debug)

///|
/// The `SessionId` brand. Source: `types.ts:19`.
pub type SessionId = @util.Branded[SessionIdTag]

///|
/// Brand a string as a `SessionId`. No validation is performed, matching the TS
/// constructor.
/// Source: `types.ts:26` `SessionId`.
pub fn session_id(id : String) -> SessionId {
  @util.brand_string(id, SessionIdTag)
}

///|
/// Sequence number of one existing event in a Session log.
///
/// Distinct from `SessionLogOffset` on purpose: a log offset is a gap, prefix
/// length, or read position and may equal the event count, while a sequence
/// number always names an event that exists. `sequence-types.spec.ts:24` asserts
/// the TS brands are not interchangeable, and `surface.mbt` relies on the split
/// to keep a window offset from being read as an identity.
/// Source: `types.ts:31` `SessionSeq`.
pub(all) enum SessionSeqTag {
  SessionSeqTag
} derive(Eq, Debug)

///|
/// The `SessionSeq` brand. Source: `types.ts:31`.
pub type SessionSeq = @util.BrandedNumber[SessionSeqTag]

///|
/// Admit a numeric value as an existing Session event position.
/// Source: `types.ts:38` `SessionSeq` — the TS constructor throws a `TypeError`;
/// the port returns the identical message as `Err`.
pub fn session_seq(value : Int) -> Result[SessionSeq, String] {
  if value < 0 {
    return Err("SessionSeq must be a non-negative safe integer, got \{value}")
  }
  Ok(@util.brand_number(value, SessionSeqTag))
}

///|
/// Re-admit a value the owning log operation has already admitted.
///
/// Package-private: this skips the check `session_seq` performs, so it is only
/// for positions that came from a validated log, never from caller input.
fn seq_of(value : Int) -> SessionSeq {
  @util.brand_number(value, SessionSeqTag)
}

///|
/// A Session log gap, prefix length, or read offset, which may equal the event
/// count.
/// Source: `types.ts:46` `SessionLogOffset`.
pub(all) enum SessionLogOffsetTag {
  SessionLogOffsetTag
} derive(Eq, Debug)

///|
/// The `SessionLogOffset` brand. Source: `types.ts:46`.
pub type SessionLogOffset = @util.BrandedNumber[SessionLogOffsetTag]

///|
/// Admit a numeric value as a Session log offset.
/// Source: `types.ts:53` `SessionLogOffset` — the TS constructor throws a
/// `TypeError`; the port returns the identical message as `Err`.
pub fn session_log_offset(value : Int) -> Result[SessionLogOffset, String] {
  if value < 0 {
    return Err(
      "SessionLogOffset must be a non-negative safe integer, got \{value}",
    )
  }
  Ok(@util.brand_number(value, SessionLogOffsetTag))
}

///|
/// Re-admit an offset the owning log operation has already admitted.
/// Package-private, for the same reason as `seq_of`.
fn offset_of(value : Int) -> SessionLogOffset {
  @util.brand_number(value, SessionLogOffsetTag)
}

///|
/// Inclusive Session event watermark, or the state before any event exists.
/// Source: `types.ts:61` `SessionSeqCursor = SessionSeq | -1` — the TS `-1`
/// sentinel cannot be a `SessionSeq`, so the port makes the two states explicit
/// instead of overloading the integer.
pub(all) enum SessionSeqCursor {
  /// No event has been processed yet.
  BeforeFirst
  /// The last processed absolute sequence.
  At(SessionSeq)
} derive(Eq, Debug)

///|
/// One existing Session event position, or explicit absence.
/// Source: `types.ts:64` `OptionalSessionSeq = SessionSeq | null`; `Option`
/// already carries the absence.
pub type OptionalSessionSeq = SessionSeq?

///|
/// Current logical Session format version, stamped into every newly written
/// `SessionHeader`.
/// Source: `types.ts:88` `SESSION_FORMAT_VERSION`. The bump rule the TS doc
/// comment states is a property of the version constant, not of this stage, so
/// the port keeps the value and the summary:
///
/// The version is a single monotonic integer with no major/minor split. Retain
/// it when older readers resume correctly, preserve safely ignorable records,
/// or refuse required features before execution, mutation, or tail repair.
/// New readers must preserve historical meanings, including logs mixing old
/// and new record representations. Bump when an existing discriminator cannot
/// prevent unsafe interpretation; a structural difference alone is
/// insufficient. Unknown fields and values require evidence of the released
/// reader's actual admission behavior. The per-event `ignorable` marker
/// governs unknown event types, not arbitrary nested payload changes.
/// Same-version readers retain earlier representations: the adjacent migration
/// chain does not run when stored and current versions match.
pub const SESSION_FORMAT_VERSION : Int = 4

///|
/// Coarse product classification for a session created as a subagent child.
/// Source: `types.ts:116` `origin?: 'subagent'` — a one-value string-literal
/// union in TS, an enum here.
pub(all) enum SessionOrigin {
  /// A session created as a subagent child. Presentation metadata, not proof
  /// that the child is continuable.
  Subagent
} derive(Eq, Debug)

///|
/// Immutable validated storage metadata, kept outside the conversation event
/// log.
/// Source: `types.ts:93` `SessionHeader`.
pub(all) struct SessionHeader {
  /// Current logical format version, stamped from `SESSION_FORMAT_VERSION`.
  /// Historical physical headers are translated before entering this record.
  version : Int
  /// The session's id (mirrors the Session's id).
  id : SessionId
  /// Non-negative safe-integer Unix epoch milliseconds when the session was
  /// created.
  ///
  /// `Int64`: `Date.now()` is ~1.75e12, which MoonBit's 32-bit `Int` cannot
  /// hold. See `SessionEvent.time` for why the widened type is an exact integer
  /// rather than the TS `number`'s `Double` counterpart.
  created_at : Int64
  /// Absolute working directory the session was created in, if any.
  cwd : String?
  /// Direct creator of a subagent Session. Ordinary forks omit this field;
  /// historical ordinary forks may retain their source id here. Presence alone
  /// does not classify a Session as a subagent — `origin` makes that
  /// distinction. Source: `types.ts:107`.
  parent_session : SessionId?
  /// Whether this Session contains a fork-inherited event prefix. The exact
  /// prefix length is Session state rather than ordinary header metadata.
  is_seeded : Bool
  origin : SessionOrigin?
  /// Delegation depth: absent (zero) for a top-level session, parent depth + 1
  /// for a subagent child. Persisted so a recursion budget survives restart and
  /// resume.
  delegation_depth : Int?
  /// Id of the agent preset this session's agent was composed from, when the
  /// deployment composes per session. Durable because the preset decides the
  /// session's tools and prompt.
  agent_preset : String?
} derive(Eq, Debug)

///|
/// Caller-supplied storage fields the store folds into a `SessionHeader`.
/// Source: `types.ts:150` — the inline `meta` object of `CreateSessionOptions`.
pub(all) struct SessionMetaOptions {
  cwd : String?
  parent_session : SessionId?
  /// Unix epoch milliseconds, in the same domain as `SessionHeader.created_at`.
  created_at : Int64?
  is_seeded : Bool?
  origin : SessionOrigin?
  delegation_depth : Int?
  agent_preset : String?
} derive(Eq, Debug)

///|
/// Options for creating a Session via the store. `seed` replays/forks an
/// existing event log; `meta` carries the caller-supplied storage fields the
/// store folds into a `SessionHeader`.
/// Source: `types.ts:137` `CreateSessionOptions`.
pub(all) struct CreateSessionOptions {
  /// Initial replay or fork history supplied at construction.
  seed : Array[SessionEvent]?
  /// Exact fork-inherited prefix length when `meta.isSeeded` is true. The
  /// constructor appends the child-owned tagged marker at the cut unless the
  /// seed already includes it followed by child-owned fork closers.
  inherited_event_count : SessionLogOffset?
  /// Storage metadata read once before publication. `isSeeded` marks fork
  /// lineage; supplying replay history alone does not make it inherited.
  meta : SessionMetaOptions?
} derive(Eq, Debug)

///|
/// Aliasing state of an adoptable Session seed. `SharedFrozen` permits deeply
/// frozen aliases plus independently owned unfrozen values in the same seed.
/// Source: `types.ts:165` `SessionSeedEventState`.
pub(all) enum SessionSeedEventState {
  Detached
  SharedFrozen
} derive(Eq, Debug)

///|
/// Adoptable storage values transferred to the store's `prepare` without another
/// copy or freeze pass.
/// Source: `types.ts:171` `RestoredSessionOptions`.
pub(all) struct RestoredSessionOptions {
  /// Events that are independently owned or already deeply frozen.
  seed : Array[SessionEvent]
  /// Independently owned storage metadata to validate and freeze in place.
  meta : SessionHeader
  /// Exact number of fork-inherited leading events decoded from storage.
  inherited_event_count : SessionLogOffset
  /// Aliasing state carried from the operation that produced the seed.
  event_state : SessionSeedEventState
} derive(Eq, Debug)

///|
/// Inputs accepted while constructing an unpublished Session.
/// Source: `types.ts:183` `PrepareSessionOptions` — a union discriminated by
/// whether the restored fields are present, made explicit here.
pub(all) enum PrepareSessionOptions {
  Created(CreateSessionOptions)
  Restored(RestoredSessionOptions)
} derive(Eq, Debug)

///|
/// Why an active agent driver was cancelled.
/// Source: `types.ts:188` `AgentCancelCause`.
pub(all) enum AgentCancelCause {
  User
  Parent
  /// A hook cancelled the driver and named its reason.
  Hook(String)
  Disposed
} derive(Eq, Debug)

///|
/// Durable cancellation cause, including imports whose original coarse record
/// carried no cause.
/// Source: `types.ts:195` `TurnEndCancelCause = AgentCancelCause | { kind:
/// 'legacy' }` — the port keeps the union shape instead of duplicating the four
/// live variants into a second five-variant enum.
pub(all) enum TurnEndCancelCause {
  Cause(AgentCancelCause)
  /// An imported record whose original coarse form carried no cause.
  Legacy
} derive(Eq, Debug)

///|
/// Why a turn ended.
/// Source: `types.ts:200` `TurnEndReasonMap` / `types.ts:224` `TurnEndReason`.
/// TS keeps the map merge-extensible so plugins add variants; the core
/// vocabulary is closed here.
pub(all) enum TurnEndReason {
  Completed
  /// A cancellation request interrupted the live turn.
  Aborted(TurnEndCancelCause)
  Blocked
  /// The turn failed. The `LlmError` facts verbatim, or `{ message,
  /// code }` flattened from any other error, where `code` is
  /// `TOOL_ACTIVATION_FAILED` for a failed tool condition and `UNKNOWN`
  /// otherwise.
  Error(@llm.LlmFailure)
  /// At least one step reached its output-token ceiling, even if a plugin
  /// continued the turn.
  MaxTokens
  /// A crash-orphaned turn was closed after the fact. The loop never emits this
  /// marker live, and the events recorded before the crash remain intact.
  Interrupted
  /// Fork-seed construction closed a turn that was still open at the fork
  /// boundary in the source session. Only fork seeds carry this marker — the
  /// loop never emits it — and the source events before the boundary remain
  /// intact in the child.
  Forked
} derive(Eq, Debug)

///|
/// Logged request state outside derived history: call config and tools.
/// Source: `types.ts:232` `EpochHeader`. The system prompt is derived history —
/// surface node 0, a `system/message` event. The latest full `request/header`
/// snapshot reconstructs the header; canonical empty optional fields are absent.
///
/// Upstream retires the request-text field as `system?: never`
/// (`types.ts:248`, `@persistenceReserved`): system prompts belong to
/// `system/message` events. The retirement needs no field here — a closed
/// struct without `system` admits exactly the values the `never`-typed field
/// admits (absent only), so the seed boundary's "must omit header.system"
/// rejection is a compile-time fact in this port (see the file header).
pub(all) struct EpochHeader {
  /// The conversation's call configuration.
  config : @llm.LlmCallConfig
  /// Effective config fields materialized from the exact adapter rather than
  /// proposed by a caller.
  adapter_defaults : @llm.LlmCallConfigAdapterDefaults?
  /// Assembled tool schemas; absent for a tool-less request.
  tools : Array[@llm.ToolSchema]?
}

///|
/// One tool schema as the JSON text the TS comparison stringifies.
/// Source: `request-header.ts:33` `sameSchema` compares
/// `JSON.stringify(a) === JSON.stringify(b)`, so the port compares the same
/// canonical text rather than a structural equality that could differ on key
/// order. `@util.deep_equal_json` is the port of `isDeepStrictEqual`, which is
/// deliberately a different relation.
fn tool_schema_json(schema : @llm.ToolSchema) -> Json {
  let fields : Map[String, Json] = Map([])
  fields["name"] = Json::string(schema.name)
  fields["description"] = Json::string(schema.description)
  fields["parameters"] = schema.parameters
  // Upstream's `ToolSchema.deferLoading?: true` is absent (not `false`) when a
  // tool does not defer, so `JSON.stringify` emits the key only for `true`.
  // Appending it last also matches the key order `schemaOf` builds.
  if schema.defer_loading {
    fields["deferLoading"] = Json::boolean(true)
  }
  Json::object(fields)
}

///|
/// Canonical JSON equality for tool schemas assembled through the same path.
/// Source: `request-header.ts:33` `sameSchema`.
pub fn same_tool_schema(a : @llm.ToolSchema, b : @llm.ToolSchema) -> Bool {
  tool_schema_json(a).stringify() == tool_schema_json(b).stringify()
}

///|
/// The two adapter-default flags, with "no defaults recorded" and "both flags
/// off" collapsed into the same reading.
///
/// Source: `request-header.ts:45` compares `a.adapterDefaults?.reasoningEffort`
/// against `b.adapterDefaults?.reasoningEffort` — two `true | undefined` values,
/// where an absent record and a record holding neither flag are both
/// `undefined`.
fn adapter_default_flags(
  defaults : @llm.LlmCallConfigAdapterDefaults?,
) -> (Bool, Bool) {
  match defaults {
    None => (false, false)
    Some(record) => (record.reasoning_effort, record.max_tokens)
  }
}

///|
/// The tool schemas in force, with an absent list read as the empty one.
/// Source: `request-header.ts:49` `a.tools ?? []`.
fn tools_or_empty(header : EpochHeader) -> Array[@llm.ToolSchema] {
  match header.tools {
    None => []
    Some(tools) => tools
  }
}

///|
/// The hand-written equality of `EpochHeader`.
/// Source: `request-header.ts:43` `headerEquals`.
pub impl Eq for EpochHeader with fn equal(self, other) {
  if !@llm.call_config_equals(self.config, other.config) {
    return false
  }
  if adapter_default_flags(self.adapter_defaults) !=
    adapter_default_flags(other.adapter_defaults) {
    return false
  }
  let left = tools_or_empty(self)
  let right = tools_or_empty(other)
  if left.length() != right.length() {
    return false
  }
  for index, tool in left {
    if !same_tool_schema(tool, right[index]) {
      return false
    }
  }
  true
}

///|
/// The hand-written `Debug` counterpart of the equality above.
pub impl Debug for EpochHeader with fn to_repr(self) {
  Repr::record({
    "config": Repr(self.config),
    "adapter_defaults": match self.adapter_defaults {
      None => Repr::literal("None")
      Some(record) =>
        Repr::ctor("LlmCallConfigAdapterDefaults", [
          (Some("reasoning_effort"), Repr(record.reasoning_effort)),
          (Some("max_tokens"), Repr(record.max_tokens)),
        ])
    },
    "tools": match self.tools {
      None => Repr::literal("None")
      Some(tools) =>
        Repr::array(
          tools.map(fn(schema) {
            Repr::literal(tool_schema_json(schema).stringify())
          }),
        )
    },
  })
}

///|
/// Registration-bound metadata for one resolved model route.
/// Source: `types.ts:242` `RequestContext`.
pub(all) struct RequestContext {
  /// Registered provider route the metadata belongs to.
  provider : String
  /// Provider-owned model id the metadata belongs to.
  model : String
  /// Maximum combined request and response context in tokens, when advertised.
  context_window : Int?
  /// Present when the route reads the latest `system` message at any position
  /// as the effective system prompt.
  system_prompt_update : @llm.SystemPromptUpdate?
} derive(Eq, Debug)

///|
/// Why a `request/header` snapshot was appended.
/// Source: `types.ts:261` `RequestHeaderReason`.
pub(all) enum RequestHeaderReason {
  /// The log's first header (a new conversation).
  Initial
  /// A loop instance's first request over a log that already has header events
  /// (process restart, fork seed).
  Resume
  /// A later request used a different header.
  Change
  /// An unchanged header began an explicitly distinct message series or followed
  /// a surface replacement.
  Series
} derive(Eq, Debug)

///|
/// Why a tool call's result carries an internal failure identity, outside the
/// model-facing content.
/// Source: `types.ts:363` — the inline `error` field of `tool/result`.
pub(all) struct ToolErrorInfo {
  name : String
  code : String
  reason : String?
} derive(Eq, Debug)

///|
/// Payload of `turn/start`. Source: `types.ts:276`.
pub(all) struct TurnStartData {
  turn : Int
} derive(Eq, Debug)

///|
/// Payload of `turn/end`. Source: `types.ts:285`.
pub(all) struct TurnEndData {
  turn : Int
  reason : TurnEndReason
} derive(Eq, Debug)

///|
/// Payload of `step/start` and `step/end`. Source: `types.ts:287` and
/// `types.ts:289` — one shape, two event types.
pub(all) struct StepData {
  turn : Int
  step : Int
} derive(Eq, Debug)

///|
/// Payload of `system/message`. Source: `types.ts:318`.
///
/// The rendered system prompt on the model-visible surface. An incapable route,
/// or a new series whose effective text differs, normalizes text to the first
/// system node; a series start whose latest surviving node already holds the
/// rendering leaves it in place. (The normalization itself is the system-prompt
/// producer's, `agent-loop/runtime_context.mbt`; this doc mirrors
/// `types.ts:325`.)
pub(all) struct SystemMessageData {
  turn : Int
  step : Int
  message : @llm.Message
} derive(Eq, Debug)

///|
/// Payload of `developer/message`: an incremental agent session change admitted
/// at the named turn and step. Source: `types.ts:311`.
pub(all) struct DeveloperMessageData {
  turn : Int
  step : Int
  message : @llm.Message
  /// Earlier `request/header` defining every tool addition; required exactly
  /// when additions are present (`surface.mbt`'s `validate_session_event_data`
  /// enforces the pairing, which is where the TS enforces it too).
  header_seq : SessionSeq?
} derive(Eq, Debug)

///|
/// Payload of `assistant/message`. Source: `types.ts:321`.
pub(all) struct AssistantMessageData {
  turn : Int
  step : Int
  message : @llm.Message
  /// Exact timed model stream, compacted without joining delta boundaries.
  stream : Array[@llm.AssistantStreamRecord]
  /// Absent when the adapter reported no token accounting.
  usage : @llm.TokenUsage?
  /// Set when a turn cancelled mid-stream finalized its delivered prefix.
  interrupted : Bool
} derive(Eq, Debug)

///|
/// Payload of `assistant/attempt`: one model attempt that committed no surface
/// message. Source: `types.ts:335`.
pub(all) struct AssistantAttemptData {
  turn : Int
  step : Int
  stream : Array[@llm.AssistantStreamRecord]
} derive(Eq, Debug)

///|
/// Payload of `tool/call`. Source: `types.ts:341`.
pub(all) struct ToolCallData {
  turn : Int
  step : Int
  /// Pairs the call with its `tool/result`.
  call_id : @llm.ToolCallId
  name : String
  /// The raw `arguments` JSON string exactly as the model produced it
  /// (unparsed).
  arguments : String
} derive(Eq, Debug)

///|
/// Payload of `tool/result`. Source: `types.ts:355`.
///
/// `meta` is a raw `@util.JsonValue` (`types.ts:16` imports `JsonValue` from
/// `@deepseek-ai/dsh-util-values`, and the base-types stage aliases that name to
/// the built-in `Json`), which has no `Debug` impl the port may reuse — orphan
/// impls are rejected — so this record's `Debug` is hand-written below.
pub(all) struct ToolResultData {
  turn : Int
  step : Int
  message : @llm.Message
  /// Allowed only when the message has `is_error` set; see
  /// `validate_session_event_data`.
  error : ToolErrorInfo?
  /// Opaque to the core (the producing tool owns its shape and reads it back in
  /// `presentResult`) but JSON-serializable.
  meta : @util.JsonValue?
} derive(Eq)

///|
/// Render one tool-result payload, with the opaque `meta` as its JSON text.
pub impl Debug for ToolResultData with fn to_repr(self) {
  Repr::record({
    "turn": Repr(self.turn),
    "step": Repr(self.step),
    "message": Repr(self.message),
    "error": Repr(self.error),
    "meta": match self.meta {
      None => Repr::literal("None")
      Some(meta) => Repr::literal(meta.stringify())
    },
  })
}

///|
/// Payload of `request/header`. Source: `types.ts:370`.
pub(all) struct RequestHeaderData {
  header : EpochHeader
  reason : RequestHeaderReason
  /// This request begins a distinct model-message series, independently of the
  /// header reason.
  starts_series : Bool
} derive(Eq, Debug)

///|
/// Payload of `session/end-seed`. Source: `types.ts:405`.
pub(all) struct SessionEndSeedData {
  /// Set on a fork child's own marker at its exact inherited-prefix cut.
  inherited : Bool
} derive(Eq, Debug)

///|
/// One of the two ordered pending-message lists owned by an agent.
/// Source: `packages/core/agent/src/types.ts:30` `InboxTarget`.
///
/// Declared here rather than in `agent/` because `agent/inbox/spliced` is a
/// member of this module's `SessionEventMap`, and a MoonBit `SessionEventData`
/// is one closed enum no other package can extend. TS reopens the map from
/// `packages/core/agent/src/types.ts:80-95` via `declare module`; the port
/// declares the vocabulary and the payload at the enum they belong to, and
/// `agent/` re-exports both (see `agent/types.mbt`).
pub(all) enum InboxTarget {
  /// Prompts awaiting individual turns.
  NextTurn
  /// Input awaiting the next step boundary.
  NextStep
} derive(Eq, Hash, Debug)

///|
/// The wire spelling of one pending list.
/// Source: `types.ts:30` — the TS union's literal members, which are also the
/// payload field names of `InboxState`.
pub fn InboxTarget::label(self : InboxTarget) -> String {
  match self {
    NextTurn => "next-turn"
    NextStep => "next-step"
  }
}

///|
/// Payload of `agent/inbox/spliced`.
/// Source: `packages/core/agent/src/types.ts:87-94`.
///
/// One normalized mutation of an agent's durable pending-message lists, applied
/// by the session-projection registry before `Session.append()` returns.
pub(all) struct InboxSplicedData {
  /// The pending list that changed.
  target : InboxTarget
  /// Splice position. TS types it `number`; a pending list index is one of the
  /// two `SessionLogOffset`-free counters the inbox owns, so `Int` is exact.
  start : Int
  /// Maximum number of messages the splice removed. `None` records a pure
  /// insertion, which is how the fold tells an append from a claim.
  removed_count : Int?
  /// Messages inserted at the resolved position.
  inserted : Array[@llm.Message]
  /// The TS `outcome?: 'canceled'` marker. TS keeps it a string so a backend
  /// can add another outcome; `canceled` is the only one this build declares,
  /// and a bool cannot silently absorb an unknown value.
  canceled : Bool
} derive(Eq, Debug)

///|
/// The appendable event payloads of the session log.
///
/// TS spells this `SessionEventMap` and makes it merge-extensible; the port
/// closes the declared members as variants and routes every other type name
/// through `Extension`. The event-type string each variant corresponds to is
/// reported by `SessionEvent::event_type`.
///
/// `Extension` carries a raw `@util.JsonValue`, so this enum's `Debug` is
/// hand-written below.
pub(all) enum SessionEventData {
  /// Opens turn `turn` before the loop claims queued input or runs pre-step.
  TurnStart(TurnStartData)
  /// Closes turn `turn` with the reason that ended it.
  TurnEnd(TurnEndData)
  /// Opens step `step` of turn `turn` — one model call plus the tool executions
  /// it requested.
  StepStart(StepData)
  /// Closes step `step` of turn `turn`.
  StepEnd(StepData)
  /// A user-role message on the model-visible surface: a direct human prompt, a
  /// synthetic injected context, or an entered goal continuation round.
  UserMessage(@llm.Message)
  /// The rendered system prompt on the model-visible surface.
  SystemMessage(SystemMessageData)
  /// An incremental agent session change admitted at the named turn and step.
  DeveloperMessage(DeveloperMessageData)
  /// Assembled assistant message for one step (derived history uses this).
  AssistantMessage(AssistantMessageData)
  /// One model attempt that committed no surface message.
  AssistantAttempt(AssistantAttemptData)
  /// The model requested one tool invocation.
  ToolCall(ToolCallData)
  /// A completed tool call's model-facing result.
  ToolResult(ToolResultData)
  /// Full header for the next request, appended inside its step before
  /// dispatch. Log-only.
  RequestHeader(RequestHeaderData)
  /// Route metadata for the next request, logged only when the route, capacity,
  /// or system prompt update mode changes. Log-only.
  RequestContextRecord(RequestContext)
  /// Marks the end of a constructor seed. Log-only.
  SessionEndSeed(SessionEndSeedData)
  /// One normalized mutation of an agent's durable pending-message lists,
  /// declared by the agent package. Log-only: it produces no model-visible
  /// message, but it is the inbox's own account of the work it consumed.
  AgentInboxSpliced(InboxSplicedData)
  /// A type this build does not model: a plugin-owned extension event, or a
  /// known-but-unmodelled event another package declares. Carries the raw type
  /// name and an opaque payload.
  Extension(String, @util.JsonValue)
} derive(Eq)

///|
/// The hand-written `Debug` for the payload enum, so every record that carries
/// one can still derive its own.
pub impl Debug for SessionEventData with fn to_repr(self) {
  let variant = fn(name : String, payload : Repr) {
    Repr::ctor(name, [(None, payload)])
  }
  match self {
    TurnStart(data) => variant("TurnStart", Repr(data))
    TurnEnd(data) => variant("TurnEnd", Repr(data))
    StepStart(data) => variant("StepStart", Repr(data))
    StepEnd(data) => variant("StepEnd", Repr(data))
    UserMessage(message) => variant("UserMessage", Repr(message))
    SystemMessage(data) => variant("SystemMessage", Repr(data))
    DeveloperMessage(data) => variant("DeveloperMessage", Repr(data))
    AssistantMessage(data) => variant("AssistantMessage", Repr(data))
    AssistantAttempt(data) => variant("AssistantAttempt", Repr(data))
    ToolCall(data) => variant("ToolCall", Repr(data))
    ToolResult(data) => variant("ToolResult", Repr(data))
    RequestHeader(data) => variant("RequestHeader", Repr(data))
    RequestContextRecord(data) => variant("RequestContextRecord", Repr(data))
    SessionEndSeed(data) => variant("SessionEndSeed", Repr(data))
    AgentInboxSpliced(data) => variant("AgentInboxSpliced", Repr(data))
    Extension(name, payload) =>
      Repr::ctor("Extension", [
        (None, Repr::string(name)),
        (None, Repr::literal(payload.stringify())),
      ])
  }
}

///|
/// How a session event entered the ordered surface. Only valid on a
/// surface-eligible event type.
/// Source: `types.ts:439` `SurfaceOp`.
pub(all) enum SurfaceOp {
  /// Added to the tail — the normal path for user/assistant/tool messages.
  Append
  /// Replaces surface nodes from `start_seq` (inclusive) through `end_seq`
  /// (inclusive) with this node. Both must exist as surface nodes in the current
  /// surface; `start_seq == end_seq` replaces a single node, and the node's
  /// `source_event_seqs` must include every shadowed surface node.
  Replace(SessionSeq, SessionSeq)
} derive(Eq, Debug)

///|
/// One immutable entry in the session log.
///
/// TS makes `surfaceOp` / `sourceEventSeqs` conditional on the event type; the
/// port keeps one record shape and enforces the same restriction in
/// `surface.mbt`'s `surface_op_of`, which is where TS enforces it at runtime too
/// (see the file header).
pub(all) struct SessionEvent {
  /// Monotonic sequence number within the session.
  seq : SessionSeq
  /// Unix epoch milliseconds.
  ///
  /// `Int64`. TS types this `number` (`types.ts:480`) and the port first used
  /// 32-bit `Int`, which cannot hold a real timestamp while the comment above
  /// still claimed milliseconds; the gate caught the contradiction. The widened
  /// type is an exact integer rather than `Double` because every accepted TS
  /// value is an integer — the TS layer that admits a time rejects a
  /// non-safe-integer one at runtime (see `llm/assistant-stream.mbt`'s header),
  /// so an integer type states that at the type level instead of re-checking it
  /// at every construction site.
  time : Int64
  data : SessionEventData
  /// Marks an event a reader may safely skip when it does not recognize the
  /// type. A reader meeting an unrecognized type without this marker MUST refuse
  /// to reconstruct the session instead of silently dropping the event.
  ignorable : Bool
  /// Required on message-producing events and forbidden on log-only ones.
  surface_op : SurfaceOp?
  /// Complete non-empty set of known earlier source-event seqs. Forbidden on
  /// `assistant/message`, which embeds its provider stream instead.
  source_event_seqs : Array[SessionSeq]?
} derive(Eq, Debug)

///|
/// One event proposed for a batched append, without an assigned sequence or
/// time.
///
/// The TS `SessionEventInput` (`types.ts:492`) is a positional tuple
/// `[type, data, opts?]`, where `opts` exists only for surface event types.
/// The port derives the type from the payload and has no type-level union
/// discrimination on tuple arity, so one record carries the payload and the
/// optional surface intent, and `session.mbt`'s `surface_op_of` enforces the
/// same "surface metadata only on surface types" rule at admission.
/// Source: `types.ts:492` `SessionEventInput`.
pub(all) struct SessionAppendInput {
  /// The event payload; snapshotted before any sequence is assigned.
  data : SessionEventData
  /// How the event enters the ordered surface; required for message-producing
  /// types and forbidden on log-only ones.
  surface_op : SurfaceOp?
  /// Complete non-empty set of known earlier source-event seqs.
  source_event_seqs : Array[SessionSeq]?
}

///|
/// The appendable event-type key of one event, plugin-owned extensions included.
/// Source: `types.ts:409` `SessionEventType`.
pub fn SessionEvent::event_type(self : SessionEvent) -> String {
  match self.data {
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
/// The message-producing event types whose events are eligible to appear on the
/// ordered surface.
/// Source: `types.ts:417` `SurfaceEventType`.
pub fn is_surface_event_type(type_name : String) -> Bool {
  match type_name {
    "system/message"
    | "developer/message"
    | "user/message"
    | "assistant/message"
    | "tool/result" => true
    _ => false
  }
}

///|
/// Whether one event is a message-producing event carrying its required surface
/// operation.
/// Source: `types.ts:424` `SurfaceEvent`.
pub fn SessionEvent::is_surface_event(self : SessionEvent) -> Bool {
  is_surface_event_type(self.event_type()) && self.surface_op is Some(_)
}

///|
/// Detail carried by the `session/not-found` remote error, produced by every
/// layer that resolves a `SessionId`.
/// Source: `types.ts:556` — a `declare module` augmentation of the typert
/// protocol's remote-error map, which has no runtime form.
pub(all) struct SessionNotFoundDetail {
  session_id : SessionId
} derive(Eq, Debug)

///|
/// Event type of an experimental plugin record: `plugin:` followed by
/// slash-separated segments of lowercase letters, digits, `.`, `_`, and `-`,
/// each segment starting with a letter or digit. A record type is never a
/// `SessionEventMap` member.
/// Source: `types.ts:519` `PluginRecordType`.
///
/// TS spells this as a template-literal type; the port carries the validated
/// name as a plain `String`, admitted by the `is_plugin_record_type` grammar
/// check in `session.mbt` — the check is runtime there exactly as upstream's
/// `PLUGIN_RECORD_TYPE` regex is, because a restored log can hold a record
/// whose name no current build declares.
pub type PluginRecordType = String

///|
/// Payloads written by experimental packages, keyed by their `plugin:` record
/// names. Source: `types.ts:527` `PluginRecordMap`.
///
/// Upstream types this as a merge-extensible interface that packages augment
/// with one field per record name, so `appendPluginRecord` can type each
/// payload. Module augmentation has no MoonBit counterpart (see the file
/// header), so the alias names the intent — every record payload is JSON, and
/// the record's owner validates what it reads back, which is upstream's own
/// rule for stored records.
pub type PluginRecordMap = Json

///|
/// One committed experimental plugin record, read from the log by
/// `Session::plugin_record_of`. The record's owner validates `data` before
/// use, because a restored record carries whatever JSON an earlier build of
/// its owner wrote, or a V3 event that a format migration renamed into the
/// `plugin:` namespace held.
/// Source: `types.ts:536` `PluginRecord`.
pub(all) struct PluginRecord {
  /// The record type, chosen by the owning plugin.
  record_type : PluginRecordType
  /// The record's position in the Session log.
  seq : SessionSeq
  /// Unix epoch milliseconds at append.
  time : Int64
  /// The JSON payload as committed.
  data : Json
} derive(Eq, Debug)
