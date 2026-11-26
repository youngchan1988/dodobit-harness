// Surface layer on top of the session event log: an ordered view of events that
// produce LLM messages. The append-only log remains the source of truth.
//
// Ported from deepseek-harness `packages/core/session/src/surface.ts` (712
// lines).
//
// Error model. The plan's `throw new Error(...)` -> `Err(...)` mapping puts
// `Result` at the boundary, so every function `surface.ts` exports returns
// `Result[_, SessionSurfaceError]` and carries the identical message text the TS
// throws. Inside, the helpers `raise` instead: MoonBit has no `Result`
// propagation operator, and the TS source is a chain of throws whose control
// flow a per-step `match` would bury under plumbing. Each public entry point is
// therefore a `try { Ok(...) } catch { error => Err(error) }` boundary over its
// raising counterpart.
//
// Deviations from the TS source, all deliberate:
// - The event-local *shape* checks are unrepresentable and therefore absent:
//   `isEventSeq` (a `SessionSeq` is always a non-negative integer), `isReplaceOp`
//   and the "invalid surfaceOp" / "invalid replace surfaceOp" rejections (a
//   `SurfaceOp` is either `Append` or a two-`SessionSeq` `Replace`), and the
//   `sourceEventSeqs` "must be an array" / "densely contain non-negative safe
//   integers" checks. `canonical-envelopes.spec.ts`'s `invalidOps` table and its
//   negative-zero replacement case exercise only those shapes, so they have no
//   ported counterpart.
// - `validateSessionEventData`'s "data must be an object", "header must be an
//   object" and "must omit header.system" rejections are likewise unreachable:
//   `SessionEventData` is a typed enum and `EpochHeader` has no `system` field
//   (retired upstream as `system?: never`; see `types.mbt`). The two "must omit
//   empty" checks and the tool-failure check are ported. The developer-role
//   checks ARE ported: a mismatched role is representable because the port's
//   `Message` is one struct for every role, so `user/message` can carry a
//   developer-role message and vice versa.
// - The developer-header binding rules (`assertDeveloperHeader`) lose two
//   shape checks to the type system: a `headerSeq` is a `SessionSeq` (never a
//   negative zero or a fraction) and the port's `ToolAddition` block has no
//   inline `tool` field to reject (`tool-addition must omit inline tool
//   definitions` is unrepresentable, mirroring upstream's `tool?: never`
//   reservation). The `deferLoading !== true` rule has no counterpart either:
//   the port's `ToolSchema.defer_loading` is a `Bool` where upstream types
//   `deferLoading?: true`, and `false` encodes the absent field (see
//   `llm/types.mbt`), so "present and false" cannot be spelled. The remaining
//   rules — exactly-one definition, complete definition (description string,
//   object parameters), earlier-header reference — are ported.
// - `isDeepEqualJson` (a hand-rolled deep comparison written to keep the module
//   free of `node:` imports) is the core `Eq for Json`, which is the same
//   structural relation. `assert_tool_result_rewrite` compares `ToolResultData`
//   records whose first content block's nested content has been blanked, which
//   is what the TS `{ ...block, content: null }` spread produces.
// - `_state.replacements` never exists in TS's incremental state either; the
//   spec asserts its absence with `Object.hasOwn`, which has no counterpart
//   here because the field simply is not declared.
// - A definition's membership is an identity test in TS (`Array.includes`, and a
//   `Set` in the fold state). The port keeps the definitions in arrays and
//   compares them with `physical_equal`, the available identity test, so a
//   definition swapped for an equal-but-distinct one still invalidates cached
//   messages.
//
// Hand-off from the base-types gate: `deepFreeze` was NOT ported (see
// `util/values.mbt`, which keeps `snapshot_json_value` as a detached lossless
// copy instead), so in-place freezing is not reproducible and this module makes
// no such guarantee. The choice taken here is the gate's option 1 — convention
// immutability at the read boundary — because `surface.ts` itself never freezes:
// it inherits whatever `index.ts` establishes, and `index.ts` is a later stage.
// Concretely:
//   * every record this module hands back is structurally immutable (no `mut`
//     fields), and the containers the specs require to be detached ARE detached:
//     `fold_surface` copies `nodes`, builds `replacements` out of freshly
//     allocated `shadowed_seqs`, and returns a `projected_messages` map created
//     by the fold rather than shared with any caller. `surface.spec.ts:314`
//     pins that detachedness.
//   * `SurfaceManager::nodes` deliberately hands out the LIVE array, because
//     `surface.spec.ts:383` asserts the reference survives a rejected candidate
//     and a later append. A caller that mutates it corrupts the manager; TS has
//     exactly the same exposure, and `Session`'s read boundary is where a
//     defensive copy belongs.

///|
/// A transition the session surface refuses.
///
/// TS throws a bare `Error`; the port carries the same text in one variant, so
/// every spec assertion on the message ports verbatim and callers get a typed
/// error at the boundary.
pub(all) suberror SessionSurfaceError {
  Rejected(String)
}

///|
/// The rejection message, byte-identical to the text `surface.ts` throws.
pub fn SessionSurfaceError::message(self : SessionSurfaceError) -> String {
  match self {
    Rejected(message) => message
  }
}

///|
pub impl Show for SessionSurfaceError with fn output(self, logger) {
  logger.write_string(self.message())
}

///|
/// Readonly history immediately before a message-projection event.
/// Source: `surface.ts:23` `SessionMessageProjectionContext`.
pub(all) struct SessionMessageProjectionContext {
  /// Current message-producing event sequences in model-visible order.
  nodes : Array[SessionSeq]
  /// Contiguous event window; entries at or beyond the candidate seq are not
  /// committed inputs.
  events : Array[SessionEvent]
  /// Absolute sequence of the window's first event.
  base_seq : SessionLogOffset
  /// Previously projected messages keyed by their original event sequences.
  messages : Map[SessionSeq, @llm.Message]
}

///|
/// Pure interpretation of one plugin-owned event that changes existing message
/// content.
/// Source: `surface.ts:35` `SessionMessageProjection`.
///
/// `project` returns the changed current messages keyed by their original
/// sequences, or `Err(message)` for the TS thrown error. It must validate the
/// complete durable decision before returning any updates, preserve message
/// identities, and publish immutable copies without mutating the input.
pub(open) trait SessionMessageProjection {
  /// The event type this definition interprets.
  fn event_type(Self) -> String

  /// Apply one candidate event to the history that precedes it.
  fn project(Self, SessionEvent, SessionMessageProjectionContext) -> Result[
    Map[SessionSeq, @llm.Message],
    String,
  ]
}

///|
/// Whether an event type can join the model-visible surface.
/// Source: `surface.ts:62` `isSurfaceEligibleType`.
pub fn is_surface_eligible_type(type_name : String) -> Bool {
  is_surface_event_type(type_name)
}

///|
/// Whether both the type and marker identify a surface event.
/// Source: `surface.ts:71` `isSurfaceEvent`.
pub fn is_surface_event(event : SessionEvent) -> Bool {
  event.is_surface_event()
}

///|
/// Whether the event appended to the surface tail — one that entered the
/// surface at its own log position and was never itself a replacement copy.
///
/// The model-visible surface deliberately shadows replaced ranges, so it is the
/// wrong source for a human transcript; append-origin events are that
/// transcript's durable source material, while replacement copies stay
/// model-only.
/// Source: `surface.ts:88` `isAppendSurfaceEvent`.
pub fn is_append_surface_event(event : SessionEvent) -> Bool {
  event.is_surface_event() && event.surface_op is Some(Append)
}

///|
/// Whether the event replaced a surface range instead of appending to the tail.
/// Source: `surface.ts:101` `isReplacementSurfaceEvent`.
pub fn is_replacement_surface_event(event : SessionEvent) -> Bool {
  event.is_surface_event() && event.surface_op is Some(Replace(_, _))
}

///|
/// Project a single event into the LLM message it derives to, or `None` when it
/// produces none — a non-surface event (attempt, boundary, log-only record) or
/// an empty-content system, developer, or assistant message. An empty
/// assistant event exists only to host a max-tokens step's usage; an empty
/// system or developer node keeps its surface position without adding a wire
/// message. A caller reconstructing model input supplies the same prefix's
/// `projected_messages` from `fold_surface`; without that map this function
/// reads original event content. Session instance methods apply the live
/// projection. Source: `surface.ts:119` `deriveEventMessage`.
pub fn derive_event_message(
  event : SessionEvent,
  projected_messages? : Map[SessionSeq, @llm.Message],
) -> @llm.Message? {
  match projected_messages {
    Some(messages) =>
      match messages.get(event.seq) {
        Some(message) => return Some(message)
        None => ()
      }
    None => ()
  }
  match event.data {
    // Ordinary prompts and injected context retain producer-owned framing.
    // See Derived history in packages/core/session/README.md.
    UserMessage(message) => Some(message)
    // Empty system and developer nodes retain their surface positions without
    // adding wire messages. An empty assistant event hosts a max-tokens step's
    // usage and must not inject a content-less turn into the provider
    // transcript.
    SystemMessage(data) =>
      if data.message.content.length() == 0 {
        None
      } else {
        Some(data.message)
      }
    DeveloperMessage(data) =>
      if data.message.content.length() == 0 {
        None
      } else {
        Some(data.message)
      }
    AssistantMessage(data) =>
      if data.message.content.length() == 0 {
        None
      } else {
        Some(data.message)
      }
    ToolResult(data) => Some(data.message)
    // A non-surface event (boundary, attempt, log-only record) projects to no
    // message. Merge-extensible union: no exhaustive-failure here.
    _ => None
  }
}

///|
/// Join values with a separator, for the diagnostic messages below.
fn join_seqs(values : Array[SessionSeq]) -> String {
  let buffer = StringBuilder()
  for index, value in values {
    if index > 0 {
      buffer.write_string(", ")
    }
    buffer.write_string(value.value.to_string())
  }
  buffer.to_string()
}

///|
/// Reject noncanonical request-header fields, developer roles/content, and
/// contradictory tool failure metadata. This does not validate complete event
/// payloads or embedded provider streams.
///
/// Source: `surface.ts:163` `validateSessionEventData`. The `subject` is the
/// caller's description of the event's location and is what makes the rejection
/// locatable.
pub fn validate_session_event_data(
  event : SessionEvent,
  subject : String,
) -> Result[Unit, SessionSurfaceError] {
  Ok(validate_session_event_data_raise(event, subject)) catch {
    error => Err(error)
  }
}

///|
/// The raising body of `validate_session_event_data`.
fn validate_session_event_data_raise(
  event : SessionEvent,
  subject : String,
) -> Unit raise SessionSurfaceError {
  // Developer-role and tool-change content checks, over the five
  // message-producing types. The port's `Message` is one struct for every
  // role, so the TS "must occur together" pairing is representable here.
  let developer_pairing = match event.data {
    UserMessage(message) => Some((message, false))
    SystemMessage(data) => Some((data.message, false))
    DeveloperMessage(data) => Some((data.message, true))
    AssistantMessage(data) => Some((data.message, false))
    ToolResult(data) => Some((data.message, false))
    _ => None
  }
  match developer_pairing {
    Some((message, is_developer_event)) => {
      if is_developer_event != (message.role is @llm.Developer) {
        raise Rejected(
          "\{subject} developer/message and developer role must occur together",
        )
      }
      if message.role != @llm.Developer {
        let mut has_tool_change = false
        for block in message.content {
          match block {
            @llm.ToolAddition(_) | @llm.ToolRemoval(_) => has_tool_change = true
            _ => ()
          }
        }
        if has_tool_change {
          raise Rejected("\{subject} tool-change blocks require developer role")
        }
      }
      if is_developer_event {
        let mut has_additions = false
        for block in message.content {
          let (kind, tool_name) = match block {
            @llm.ToolAddition(name) => ("tool-addition", name)
            @llm.ToolRemoval(name) => ("tool-removal", name)
            _ => continue
          }
          if tool_name.length() == 0 {
            raise Rejected("\{subject} \{kind} requires a nonempty toolName")
          }
          if kind == "tool-addition" {
            has_additions = true
          }
        }
        // `headerSeq` is required exactly when tool additions are present.
        // The inline-definition rejection (`tool-addition must omit inline
        // tool definitions`) is unrepresentable: the port's `ToolAddition`
        // block has no inline `tool` field (see the file header).
        let header_seq = match event.data {
          DeveloperMessage(data) => data.header_seq
          _ => None
        }
        if has_additions && header_seq is None {
          raise Rejected(
            "\{subject} requires headerSeq exactly when tool additions are present",
          )
        }
        if !has_additions && header_seq is Some(_) {
          raise Rejected(
            "\{subject} requires headerSeq exactly when tool additions are present",
          )
        }
      }
    }
    None => ()
  }
  match event.data {
    RequestHeader(data) => {
      match data.header.tools {
        Some(tools) =>
          if tools.length() == 0 {
            raise Rejected("\{subject} must omit empty tools")
          }
        None => ()
      }
      match data.header.adapter_defaults {
        Some(defaults) =>
          if !defaults.reasoning_effort && !defaults.max_tokens {
            raise Rejected("\{subject} must omit empty adapterDefaults")
          }
        None => ()
      }
    }
    ToolResult(data) =>
      match data.error {
        None => ()
        Some(_) =>
          // The failure identity is allowed only when the tool-result
          // message itself says the call failed.
          if !(data.message.is_error is Some(true)) {
            raise Rejected("\{subject} error requires message.isError === true")
          }
      }
    _ => ()
  }
}

///|
/// One replacement operation observed while folding a session surface.
/// Source: `surface.ts:202` `SurfaceFoldReplacement`.
pub(all) struct SurfaceFoldReplacement {
  /// Seq of the event that replaced the prior surface range.
  seq : SessionSeq
  /// Declared inclusive start seq of the replaced surface range.
  start : SessionSeq
  /// Declared inclusive end seq of the replaced surface range.
  end : SessionSeq
  /// Actual surface entries removed by the operation, in surface order.
  shadowed_seqs : Array[SessionSeq]
} derive(Eq, Debug)

///|
/// Complete result of replaying the surface operations in a session log.
/// Source: `surface.ts:214` `SurfaceFoldResult`.
pub(all) struct SurfaceFoldResult {
  /// Current surface event sequences in model-visible order.
  nodes : Array[SessionSeq]
  /// Replacement operations in event order.
  replacements : Array[SurfaceFoldReplacement]
  /// Immutable projected messages, keyed by their original event sequences.
  projected_messages : Map[SessionSeq, @llm.Message]
} derive(Eq, Debug)

///|
/// Mutable state shared by complete and incremental folds.
/// Source: `surface.ts:234` `SurfaceFoldState`.
priv struct SurfaceFoldState {
  nodes : Array[SessionSeq]
  mut replace_generation : Int
  mut content_generation : Int
  projected_messages : Map[SessionSeq, @llm.Message]
  /// The definitions whose results the cached messages came from, in first-use
  /// order. TS holds them in a `Set` keyed by object identity.
  projections : Array[&SessionMessageProjection]
}

///|
/// A validated replacement transition that has not mutated fold state yet.
/// Source: `surface.ts:243` `SurfaceReplacePlan`.
priv struct SurfaceReplacePlan {
  seq : SessionSeq
  start : SessionSeq
  end : SessionSeq
  shadowed_seqs : Array[SessionSeq]
  start_idx : Int
  end_idx : Int
}

///|
/// One validated surface transition that has not mutated fold state yet.
/// Source: `surface.ts:250` `SurfacePlan`.
priv enum SurfacePlan {
  AppendPlan(SessionSeq)
  ReplacePlan(SurfaceReplacePlan)
  ProjectPlan(&SessionMessageProjection, Map[SessionSeq, @llm.Message])
}

///|
/// Create an empty surface fold state.
/// Source: `surface.ts:256` `createFoldState`.
fn create_fold_state() -> SurfaceFoldState {
  {
    nodes: [],
    replace_generation: 0,
    content_generation: 0,
    projected_messages: Map([]),
    projections: [],
  }
}

///|
/// Clone one fold state so a batch can be planned against a copy.
/// Source: `surface.ts:663-668` `prepareBatch`'s staged state.
fn clone_fold_state(state : SurfaceFoldState) -> SurfaceFoldState {
  let messages : Map[SessionSeq, @llm.Message] = Map([])
  for entry in state.projected_messages {
    messages.set(entry.0, entry.1)
  }
  {
    nodes: state.nodes.copy(),
    replace_generation: state.replace_generation,
    content_generation: state.content_generation,
    projected_messages: messages,
    projections: state.projections.copy(),
  }
}

///|
/// Validate event-local surface eligibility and return its operation.
/// Source: `surface.ts:281` `surfaceOpOf`.
fn surface_op_of(event : SessionEvent) -> SurfaceOp? raise SessionSurfaceError {
  let type_name = event.event_type()
  if !is_surface_eligible_type(type_name) {
    // Unknown ignorable records retain opaque metadata without affecting
    // history.
    if !is_known_session_event_type(type_name) && event.ignorable {
      return None
    }
    match event.surface_op {
      Some(_) =>
        raise Rejected(
          "session event \"\{type_name}\" is not surface-eligible and cannot carry surfaceOp",
        )
      None => ()
    }
    match event.source_event_seqs {
      Some(_) =>
        raise Rejected(
          "session event \"\{type_name}\" is not surface-eligible and cannot carry sourceEventSeqs",
        )
      None => ()
    }
    return None
  }
  match event.surface_op {
    None =>
      raise Rejected(
        "session event \"\{type_name}\" is surface-eligible and requires a surfaceOp marker",
      )
    Some(op) => Some(op)
  }
}

///|
/// Validate cited source-event seqs against prior log entries and the
/// replacement range.
/// Source: `surface.ts:309` `assertSourceEventReferences`.
fn assert_source_event_references(
  event : SessionEvent,
  shadowed_seqs : Array[SessionSeq],
) -> Unit raise SessionSurfaceError {
  let raw = event.source_event_seqs
  if event.event_type() == "assistant/message" && raw is Some(_) {
    raise Rejected(
      "assistant/message embeds its source stream and cannot carry sourceEventSeqs",
    )
  }
  let sources : Map[SessionSeq, Unit] = Map([])
  match raw {
    Some(values) => {
      if values.length() == 0 {
        raise Rejected("sourceEventSeqs must not be empty")
      }
      let mut non_earlier : SessionSeq? = None
      for source in values {
        sources[source] = ()
        if non_earlier is None && source.value >= event.seq.value {
          non_earlier = Some(source)
        }
      }
      if sources.length() != values.length() {
        raise Rejected("sourceEventSeqs must not contain duplicates")
      }
      match non_earlier {
        Some(seq) =>
          raise Rejected(
            "sourceEventSeqs must reference earlier events: \{seq.value} >= current seq \{event.seq.value}",
          )
        None => ()
      }
    }
    None => ()
  }
  let missing : Array[SessionSeq] = []
  for seq in shadowed_seqs {
    if !sources.contains(seq) {
      missing.push(seq)
    }
  }
  if missing.length() > 0 {
    raise Rejected(
      "surface replace: sourceEventSeqs must include every shadowed surface node; missing \{join_seqs(missing)}",
    )
  }
}

///|
/// Resolve tool additions against their immutable historical request header.
/// Source: `surface.ts:367` `assertDeveloperHeader`.
///
/// Runs the event-local developer checks again (the TS calls
/// `validateSessionEventData` first, which is idempotent here), then binds
/// every `tool-addition` block to exactly one complete definition in the
/// referenced earlier `request/header`. The `deferLoading !== true`
/// rejection has no counterpart — the port's `Bool` encodes the absent field
/// as `false` (see the file header).
///
/// `read` resolves an absolute seq to the event at that position, including
/// candidates the caller has not committed yet; `None` is a seq outside the
/// readable window (TS's `undefined` array slot).
fn assert_developer_header(
  event : SessionEvent,
  read : (Int) -> SessionEvent?,
) -> Unit raise SessionSurfaceError {
  let data = match event.data {
    DeveloperMessage(data) => data
    _ => return
  }
  validate_session_event_data_raise(
    event,
    "developer/message at seq \{event.seq.value}",
  )
  let header_seq = match data.header_seq {
    None => return
    Some(header_seq) => header_seq
  }
  let header_event = read(header_seq.value)
  let tools = match header_event {
    Some({ data: RequestHeader(header), .. }) =>
      if header_seq.value < event.seq.value {
        header.header.tools
      } else {
        raise Rejected(
          "developer/message headerSeq must reference an earlier request/header",
        )
      }
    _ =>
      raise Rejected(
        "developer/message headerSeq must reference an earlier request/header",
      )
  }
  match tools {
    Some(tools) =>
      for block in data.message.content {
        let tool_name = match block {
          @llm.ToolAddition(name) => name
          _ => continue
        }
        let definitions = tools.filter(fn(tool) { tool.name == tool_name })
        if definitions.length() != 1 {
          raise Rejected(
            "developer/message tool-addition \"\{tool_name}\" must name exactly one tool in headerSeq \{header_seq.value}",
          )
        }
        let definition = definitions[0]
        if definition.description.length() == 0 ||
          !is_json_object(definition.parameters) {
          raise Rejected(
            "developer/message tool-addition \"\{tool_name}\" requires a complete tool definition in headerSeq \{header_seq.value}",
          )
        }
      }
    None =>
      // An addition against a tool-less header names zero tools, the same
      // "exactly one" violation an ambiguous name produces.
      for block in data.message.content {
        match block {
          @llm.ToolAddition(tool_name) =>
            raise Rejected(
              "developer/message tool-addition \"\{tool_name}\" must name exactly one tool in headerSeq \{header_seq.value}",
            )
          _ => ()
        }
      }
  }
}

///|
/// Whether one JSON value is an object, the shape a tool's `parameters` must
/// hold. Source: `surface.ts:387` `isRecord(definition.parameters)`.
fn is_json_object(value : Json) -> Bool {
  value is Json::Object(_)
}

///|
/// Validate one event's surface metadata without checking membership in a log
/// or surface. Unknown ignorable records retain opaque metadata and never change
/// the surface.
/// Source: `surface.ts:353` `validateSurfaceMetadata`.
pub fn validate_surface_metadata(
  event : SessionEvent,
) -> Result[SurfaceOp?, SessionSurfaceError] {
  Ok(validate_surface_metadata_raise(event)) catch {
    error => Err(error)
  }
}

///|
/// The raising body of `validate_surface_metadata`.
fn validate_surface_metadata_raise(
  event : SessionEvent,
) -> SurfaceOp? raise SessionSurfaceError {
  let op = surface_op_of(event)
  match op {
    Some(Replace(start, end)) =>
      if start.value >= event.seq.value || end.value >= event.seq.value {
        raise Rejected(
          "surface replace at seq \{event.seq.value}: startSeq and endSeq must reference earlier events",
        )
      }
    _ => ()
  }
  if op is Some(_) {
    assert_source_event_references(event, [])
  }
  op
}

///|
/// A located replacement range inside the current surface.
priv struct ReplaceRange {
  start_idx : Int
  end_idx : Int
  shadowed_seqs : Array[SessionSeq]
}

///|
/// Locate one replacement range without mutating the current fold state.
/// Source: `surface.ts:364` `replacementRange`.
fn replacement_range(
  state : SurfaceFoldState,
  start : SessionSeq,
  end : SessionSeq,
) -> ReplaceRange raise SessionSurfaceError {
  let start_idx = match state.nodes.search(start) {
    Some(index) => index
    None =>
      raise Rejected(
        "surface replace: start seq \{start.value} not found in surface",
      )
  }
  let end_idx = match state.nodes.search(end) {
    Some(index) => index
    None =>
      raise Rejected(
        "surface replace: end seq \{end.value} not found in surface",
      )
  }
  if start_idx > end_idx {
    raise Rejected(
      "surface replace: start seq \{start.value} (index \{start_idx}) is after end seq \{end.value} (index \{end_idx})",
    )
  }
  let shadowed : Array[SessionSeq] = []
  for index in start_idx..<=end_idx {
    shadowed.push(state.nodes[index])
  }
  { start_idx, end_idx, shadowed_seqs: shadowed, }
}

///|
/// One message with its model-facing content blanked.
///
/// Source: `surface.ts:470` builds `{ ...message, content: null }` for both
/// sides of the comparison: the WHOLE content array is excluded, so a
/// tool/result surface replacement may change only the message content — never
/// the identity, role, source, call correlation, or any settled metadata.
fn blank_message_content(message : @llm.Message) -> @llm.Message {
  {
    id: message.id,
    role: message.role,
    content: [],
    source: message.source,
    tool_call_id: message.tool_call_id,
    is_error: message.is_error,
  }
}

///|
/// The comparable shape of one tool result: everything except the message's
/// model-facing content.
fn tool_result_shape(data : ToolResultData) -> ToolResultData {
  {
    turn: data.turn,
    step: data.step,
    message: blank_message_content(data.message),
    error: data.error,
    meta: data.meta,
  }
}

///|
/// Restrict a tool-result replacement to one current result's content.
/// Source: `surface.ts:405` `assertToolResultRewrite`.
fn assert_tool_result_rewrite(
  event : SessionEvent,
  shadowed_seqs : Array[SessionSeq],
  read : (Int) -> SessionEvent?,
) -> Unit raise SessionSurfaceError {
  let replacement = match event.data {
    ToolResult(data) => data
    _ => return
  }
  if shadowed_seqs.length() != 1 {
    raise Rejected(
      "tool/result surface replacement must rewrite exactly one current node",
    )
  }
  for original_seq in shadowed_seqs {
    let original = match read(original_seq.value) {
      Some({ data: ToolResult(data), .. }) => Some(data)
      _ => None
    }
    match original {
      None =>
        raise Rejected(
          "tool/result surface replacement must target a current tool/result",
        )
      Some(original) =>
        if tool_result_shape(original) != tool_result_shape(replacement) {
          raise Rejected(
            "tool/result surface replacement may change only content",
          )
        }
    }
  }
}

///|
/// Protect the system prompt at surface node 0. A replacement covering node 0
/// while that node is a `system/message` must itself be a `system/message` over
/// exactly that node; later system nodes carry no protection and a compaction
/// range may shadow them.
/// Source: `surface.ts:444` `assertSystemHeadRewrite`.
fn assert_system_head_rewrite(
  event : SessionEvent,
  state : SurfaceFoldState,
  start_idx : Int,
  shadowed_seqs : Array[SessionSeq],
  read : (Int) -> SessionEvent?,
) -> Unit raise SessionSurfaceError {
  if start_idx != 0 {
    return
  }
  let head_is_system = match read(state.nodes[0].value) {
    Some({ data: SystemMessage(_), .. }) => true
    _ => false
  }
  if !head_is_system {
    return
  }
  if event.event_type() != "system/message" || shadowed_seqs.length() != 1 {
    raise Rejected(
      "surface replace: node 0 holds the system prompt and may be rewritten only by a system/message over exactly that node",
    )
  }
}

///|
/// Whether one definition is already recorded, by identity.
///
/// Contract: the caller must pass the SAME `&SessionMessageProjection` that is
/// stored in `projections`, not a fresh coercion of the same struct value. Under
/// wasm-gc every coercion of a concrete value to this trait reference allocates
/// a new trait object, so two coercions of the same definition are not
/// `physical_equal`; the default (JS) target happens to share one object. Folding
/// and assertion therefore carry references taken from the caller's array
/// (see `find_projection` and `ProjectPlan`) and never re-coerce a value.
/// A caller that re-coerces per call will see the definition as absent, so it
/// must bind the reference once and reuse it.
/// Source: `surface.ts:526` `state.projections.add(plan.projection)`.
fn holds_projection(
  projections : Array[&SessionMessageProjection],
  projection : &SessionMessageProjection,
) -> Bool {
  for existing in projections {
    if physical_equal(existing, projection) {
      return true
    }
  }
  false
}

///|
/// Find the projection registered for one event type.
/// Source: `surface.ts:473` `projections.find(item => item.type === event.type)`.
fn find_projection(
  projections : Array[&SessionMessageProjection],
  type_name : String,
) -> &SessionMessageProjection? {
  for projection in projections {
    if projection.event_type() == type_name {
      return Some(projection)
    }
  }
  None
}

///|
/// Resolve one absolute seq against the committed window plus, when supplied,
/// the candidates immediately following it. TS's `read` closure in
/// `planSurfaceEvent` has the same offset arithmetic and returns `undefined`
/// outside the combined window.
/// Source: `surface.ts:526-529` `planSurfaceEvent`'s `read`.
fn read_window_event(
  events : Array[SessionEvent],
  base_seq : SessionLogOffset,
  candidates : Array[SessionEvent]?,
  seq : Int,
) -> SessionEvent? {
  let index = seq - base_seq.value
  if index < 0 {
    return None
  }
  if index < events.length() {
    return Some(events[index])
  }
  match candidates {
    None => None
    Some(candidates) => {
      let offset = index - events.length()
      if offset < candidates.length() {
        Some(candidates[offset])
      } else {
        None
      }
    }
  }
}

///|
/// Validate one event at its replay boundary and prepare its atomic fold
/// transition.
/// Source: `surface.ts:461` `planSurfaceEvent`. `candidates` are the
/// consecutive events that will follow the committed window; a projection's
/// context sees the combined window, and every earlier-position read resolves
/// through both, which is what lets one batch reference an event inside it.
fn plan_surface_event(
  state : SurfaceFoldState,
  event : SessionEvent,
  expected_seq : SessionSeq,
  events : Array[SessionEvent],
  base_seq : SessionLogOffset,
  projections : Array[&SessionMessageProjection],
  candidates? : Array[SessionEvent],
) -> SurfacePlan? raise SessionSurfaceError {
  if event.seq != expected_seq {
    raise Rejected(
      "session event seq \{event.seq.value} is not contiguous; expected \{expected_seq.value}",
    )
  }
  let surface_op = validate_surface_metadata_raise(event)
  let read = fn(seq : Int) -> SessionEvent? {
    read_window_event(events, base_seq, candidates, seq)
  }
  assert_developer_header(event, read)
  match find_projection(projections, event.event_type()) {
    Some(projection) => {
      // The TS getter materializes the combined window only when a projection
      // reads it; the port builds the one array at the same point.
      let window = match candidates {
        None => events
        Some(candidates) => {
          let window = events.copy()
          for event in candidates {
            window.push(event)
          }
          window
        }
      }
      let messages = match
        projection.project(event, {
          nodes: state.nodes,
          events: window,
          base_seq,
          messages: state.projected_messages,
        }) {
        Ok(messages) => messages
        // A plugin's own rejection travels as the fold's rejection.
        Err(message) => raise Rejected(message)
      }
      return Some(ProjectPlan(projection, messages))
    }
    None => ()
  }
  if requires_message_projection(event.event_type()) {
    raise Rejected(
      "session event \"\{event.event_type()}\" requires a message projection; load its owning plugin or supply its projection definition",
    )
  }
  let op = match surface_op {
    None => return None
    Some(op) => op
  }
  match op {
    Append => Some(AppendPlan(event.seq))
    Replace(start, end) => {
      let range = replacement_range(state, start, end)
      assert_source_event_references(event, range.shadowed_seqs)
      assert_tool_result_rewrite(event, range.shadowed_seqs, read)
      assert_system_head_rewrite(
        event,
        state,
        range.start_idx,
        range.shadowed_seqs,
        read,
      )
      Some(
        ReplacePlan({
          seq: event.seq,
          start,
          end,
          shadowed_seqs: range.shadowed_seqs,
          start_idx: range.start_idx,
          end_idx: range.end_idx,
        }),
      )
    }
  }
}

///|
/// Remove the inclusive range `start_idx..=end_idx` and write `value` at
/// `start_idx`, in place, so the surface array keeps its identity.
/// Source: `surface.ts:520` `state.nodes.splice(...)`.
fn splice_one(
  nodes : Array[SessionSeq],
  start_idx : Int,
  end_idx : Int,
  value : SessionSeq,
) -> Unit {
  let removed = end_idx - start_idx + 1
  let tail = nodes.length() - end_idx - 1
  for offset in 0..<tail {
    nodes[start_idx + 1 + offset] = nodes[end_idx + 1 + offset]
  }
  for _ in 0..<(removed - 1) {
    nodes.pop() |> ignore
  }
  nodes[start_idx] = value
}

///|
/// Commit one previously validated surface transition.
/// Source: `surface.ts:513` `applySurfacePlan`.
fn apply_surface_plan(
  state : SurfaceFoldState,
  plan : SurfacePlan?,
) -> SurfaceFoldReplacement? {
  match plan {
    Some(AppendPlan(seq)) => state.nodes.push(seq)
    Some(ReplacePlan(replacement)) => {
      splice_one(
        state.nodes,
        replacement.start_idx,
        replacement.end_idx,
        replacement.seq,
      )
      state.replace_generation = state.replace_generation + 1
      state.content_generation = state.content_generation + 1
    }
    Some(ProjectPlan(projection, messages)) => {
      for entry in messages {
        state.projected_messages[entry.0] = entry.1
      }
      if !holds_projection(state.projections, projection) {
        state.projections.push(projection)
      }
      state.content_generation = state.content_generation + 1
    }
    None => ()
  }
  match plan {
    Some(ReplacePlan(replacement)) =>
      Some({
        seq: replacement.seq,
        start: replacement.start,
        end: replacement.end,
        shadowed_seqs: replacement.shadowed_seqs,
      })
    _ => None
  }
}

///|
/// Apply one event and return replacement metadata only when one occurred.
/// Source: `surface.ts:500` `applySurfaceEvent`.
fn apply_surface_event(
  state : SurfaceFoldState,
  event : SessionEvent,
  expected_seq : SessionSeq,
  events : Array[SessionEvent],
  base_seq : SessionLogOffset,
  projections : Array[&SessionMessageProjection],
) -> SurfaceFoldReplacement? raise SessionSurfaceError {
  let plan = plan_surface_event(
    state, event, expected_seq, events, base_seq, projections,
  )
  apply_surface_plan(state, plan)
}

///|
/// Replay a complete session log through the canonical surface fold.
/// Source: `surface.ts:544` `foldSurface`.
pub fn fold_surface(
  events : Array[SessionEvent],
  projections? : Array[&SessionMessageProjection],
) -> Result[SurfaceFoldResult, SessionSurfaceError] {
  Ok(fold_surface_raise(events, projections?)) catch {
    error => Err(error)
  }
}

///|
/// The raising body of `fold_surface`.
fn fold_surface_raise(
  events : Array[SessionEvent],
  projections? : Array[&SessionMessageProjection],
) -> SurfaceFoldResult raise SessionSurfaceError {
  let state = create_fold_state()
  let replacements : Array[SurfaceFoldReplacement] = []
  let definitions = match projections {
    None => []
    Some(definitions) => definitions
  }
  for index, event in events {
    let replacement = apply_surface_event(
      state,
      event,
      seq_of(index),
      events,
      offset_of(0),
      definitions,
    )
    match replacement {
      Some(replacement) => replacements.push(replacement)
      None => ()
    }
  }
  // Detached copies: the caller owns the result, and mutating it must not
  // reach back into the fold.
  let nodes : Array[SessionSeq] = []
  for node in state.nodes {
    nodes.push(node)
  }
  { nodes, replacements, projected_messages: state.projected_messages, }
}

///|
/// A candidate already validated by `validate_next`, pending exact log
/// admission.
/// Source: `surface.ts:568` `_pendingPlan`.
priv struct PendingPlan {
  event : SessionEvent
  expected_seq : SessionSeq
  plan : SurfacePlan?
}

///|
/// Incremental ordered surface view and append-boundary validator.
/// Source: `surface.ts:562` `SurfaceManager`.
pub(all) struct SurfaceManager {
  /// Contiguous complete log or loaded event window.
  priv log : Array[SessionEvent]
  /// Absolute sequence of the window's first event.
  priv base_seq : SessionLogOffset
  /// Live borrowed definitions; removing a used definition invalidates further
  /// reads.
  priv projections : Array[&SessionMessageProjection]
  /// Shared transition state; replacement history is not retained.
  priv state : SurfaceFoldState
  /// Last processed absolute seq.
  priv mut last_processed_seq : SessionSeqCursor
  priv mut pending_plan : PendingPlan?
}

///|
/// Build one incremental surface view over a log or a loaded window.
/// Source: `surface.ts:575` `constructor`.
pub fn SurfaceManager::new(
  log : Array[SessionEvent],
  base_seq? : SessionLogOffset,
  projections? : Array[&SessionMessageProjection],
) -> SurfaceManager {
  let base = match base_seq {
    None => offset_of(0)
    Some(base) => base
  }
  let definitions = match projections {
    None => []
    Some(definitions) => definitions
  }
  let last_processed = if base.value == 0 {
    BeforeFirst
  } else {
    At(seq_of(base.value - 1))
  }
  {
    log,
    base_seq: base,
    projections: definitions,
    state: create_fold_state(),
    last_processed_seq: last_processed,
    pending_plan: None,
  }
}

///|
/// Validate the next candidate without mutating the committed surface.
/// Source: `surface.ts:587` `validateNext`.
pub fn SurfaceManager::validate_next(
  self : SurfaceManager,
  event : SessionEvent,
) -> Result[Unit, SessionSurfaceError] {
  Ok(self.validate_next_raise(event)) catch {
    error => Err(error)
  }
}

///|
/// The raising body of `validate_next`.
fn SurfaceManager::validate_next_raise(
  self : SurfaceManager,
  event : SessionEvent,
) -> Unit raise SessionSurfaceError {
  self.assert_projections()
  self.process_delta()
  let expected_seq = seq_of(self.base_seq.value + self.log.length())
  let plan = plan_surface_event(
    self.state,
    event,
    expected_seq,
    self.log,
    self.base_seq,
    self.projections,
  )
  self.pending_plan = Some({ event, expected_seq, plan, })
}

///|
/// Validate consecutive candidates against an isolated surface fold and return
/// the callback that adopts the validated result.
/// Source: `surface.ts:660` `prepareBatch`.
///
/// The committed surface is untouched until the returned callback runs, so a
/// rejected member leaves both the log and the surface at their previous
/// position. A batch of plain appends is planned against the live state (pure
/// reads only); any replacement or projected event stages the plan on a copy of
/// the fold state, because the next member must see the previous member's
/// effect.
pub fn SurfaceManager::prepare_batch(
  self : SurfaceManager,
  events : Array[SessionEvent],
) -> Result[() -> Unit, SessionSurfaceError] {
  Ok(self.prepare_batch_raise(events)) catch {
    error => Err(error)
  }
}

///|
/// The raising body of `prepare_batch`.
fn SurfaceManager::prepare_batch_raise(
  self : SurfaceManager,
  events : Array[SessionEvent],
) -> (() -> Unit) raise SessionSurfaceError {
  self.assert_projections()
  self.process_delta()
  if events.length() == 0 {
    return fn() { () }
  }
  let start = self.base_seq.value + self.log.length()
  let last_seq = seq_of(start + events.length() - 1)
  let plans : Array[SurfacePlan?] = []
  if self.batch_is_append_only(events) {
    for index, event in events {
      plans.push(
        plan_surface_event(
          self.state,
          event,
          seq_of(start + index),
          self.log,
          self.base_seq,
          self.projections,
          candidates=events,
        ),
      )
    }
    return fn() {
      for plan in plans {
        apply_surface_plan(self.state, plan) |> ignore
      }
      self.last_processed_seq = At(last_seq)
      self.pending_plan = None
    }
  }
  let staged = clone_fold_state(self.state)
  for index, event in events {
    let plan = plan_surface_event(
      staged,
      event,
      seq_of(start + index),
      self.log,
      self.base_seq,
      self.projections,
      candidates=events,
    )
    apply_surface_plan(staged, plan) |> ignore
    plans.push(plan)
  }
  fn() {
    for plan in plans {
      apply_surface_plan(self.state, plan) |> ignore
    }
    self.last_processed_seq = At(last_seq)
    self.pending_plan = None
  }
}

///|
/// Whether every member only appends and no member needs a projection.
/// Source: `surface.ts:664-666` the fast-path predicate.
fn SurfaceManager::batch_is_append_only(
  self : SurfaceManager,
  events : Array[SessionEvent],
) -> Bool {
  for event in events {
    match event.surface_op {
      None => ()
      Some(Append) => ()
      Some(Replace(_, _)) => return false
    }
    if find_projection(self.projections, event.event_type()) is Some(_) {
      return false
    }
  }
  true
}

///|
/// Monotonic count of folded positional replacements.
/// Source: `surface.ts:598` `replaceGeneration`.
pub fn SurfaceManager::replace_generation(
  self : SurfaceManager,
) -> Result[Int, SessionSurfaceError] {
  Ok(self.replace_generation_raise()) catch {
    error => Err(error)
  }
}

///|
/// The raising body of `replace_generation`.
fn SurfaceManager::replace_generation_raise(
  self : SurfaceManager,
) -> Int raise SessionSurfaceError {
  self.assert_projections()
  self.process_delta()
  self.state.replace_generation
}

///|
/// Monotonic count of committed changes to existing model-visible content.
/// Source: `surface.ts:605` `contentGeneration`.
pub fn SurfaceManager::content_generation(
  self : SurfaceManager,
) -> Result[Int, SessionSurfaceError] {
  Ok(self.content_generation_raise()) catch {
    error => Err(error)
  }
}

///|
/// The raising body of `content_generation`.
fn SurfaceManager::content_generation_raise(
  self : SurfaceManager,
) -> Int raise SessionSurfaceError {
  self.assert_projections()
  self.process_delta()
  self.state.content_generation
}

///|
/// Project one message with every committed message projection applied.
/// Source: `surface.ts:617` `deriveEventMessage`.
pub fn SurfaceManager::derive_event_message(
  self : SurfaceManager,
  event : SessionEvent,
) -> Result[@llm.Message?, SessionSurfaceError] {
  Ok(self.derive_event_message_raise(event)) catch {
    error => Err(error)
  }
}

///|
/// The raising body of `derive_event_message`.
fn SurfaceManager::derive_event_message_raise(
  self : SurfaceManager,
  event : SessionEvent,
) -> @llm.Message? raise SessionSurfaceError {
  self.assert_projections()
  self.process_delta()
  derive_event_message(event, projected_messages=self.state.projected_messages)
}

///|
/// Surface event sequences in model-visible order.
///
/// The returned array IS the live surface, not a copy: a caller observes later
/// appends through it, and mutating it would corrupt the manager. TS hands out
/// the same live reference from its `nodes` getter.
/// Source: `surface.ts:624` `nodes`.
pub fn SurfaceManager::nodes(
  self : SurfaceManager,
) -> Result[Array[SessionSeq], SessionSurfaceError] {
  Ok(self.nodes_raise()) catch {
    error => Err(error)
  }
}

///|
/// The raising body of `nodes`.
fn SurfaceManager::nodes_raise(
  self : SurfaceManager,
) -> Array[SessionSeq] raise SessionSurfaceError {
  self.assert_projections()
  self.process_delta()
  self.state.nodes
}

///|
/// Fold events appended since the previous access.
/// Source: `surface.ts:631` `_processDelta`.
fn SurfaceManager::process_delta(
  self : SurfaceManager,
) -> Unit raise SessionSurfaceError {
  let tail_seq = self.base_seq.value + self.log.length() - 1
  let mut seq = match self.last_processed_seq {
    BeforeFirst => 0
    At(last) => last.value + 1
  }
  while seq <= tail_seq {
    let index = seq - self.base_seq.value
    let event = self.log[index]
    let pending = self.pending_plan
    let committed = match pending {
      Some(pending) =>
        pending.event == event && pending.expected_seq.value == seq
      None => false
    }
    if committed {
      match pending {
        Some(pending) => apply_surface_plan(self.state, pending.plan) |> ignore
        None => ()
      }
    } else {
      apply_surface_event(
        self.state,
        event,
        seq_of(seq),
        self.log,
        self.base_seq,
        self.projections,
      )
      |> ignore
    }
    match pending {
      Some(pending) =>
        if pending.expected_seq.value <= seq {
          self.pending_plan = None
        }
      None => ()
    }
    self.last_processed_seq = At(seq_of(seq))
    seq = seq + 1
  }
}

///|
/// Cached messages cannot outlive the definitions that interpreted their log.
/// Source: `surface.ts:649` `_assertProjections`.
fn SurfaceManager::assert_projections(
  self : SurfaceManager,
) -> Unit raise SessionSurfaceError {
  let mut pending_plan : SurfacePlan? = None
  match self.pending_plan {
    Some(pending) => {
      let index = pending.expected_seq.value - self.base_seq.value
      if index >= 0 &&
        index < self.log.length() &&
        self.log[index] == pending.event {
        pending_plan = pending.plan
      }
    }
    None => ()
  }
  let required : Array[&SessionMessageProjection] = []
  for projection in self.state.projections {
    required.push(projection)
  }
  match pending_plan {
    Some(ProjectPlan(projection, _)) => required.push(projection)
    _ => ()
  }
  for projection in required {
    if !holds_projection(self.projections, projection) {
      raise Rejected(
        "session message projection \"\{projection.event_type()}\" was removed or replaced; restore the session with its owning plugin",
      )
    }
  }
}
