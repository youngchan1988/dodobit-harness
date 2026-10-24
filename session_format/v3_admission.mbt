// Released v3 admission: physical frame structure, event envelopes, canonical
// payloads, and the protected system-head relationship.
//
// Ported from deepseek-harness
// `packages/session/session-format-v2-to-v3/src/payload.ts` (371 lines) and
// `.../validation.ts` (120 lines).
//
// Deviations from the TS source, all deliberate:
// - `assertV3Event`'s envelope key check is split in two. The exact-key check
//   belongs to the physical decoder (`codec.mbt`), which is the only place a
//   raw row exists; by the time an event reaches this module it is a closed
//   struct that cannot carry an unaudited member. `assert_v3_event` therefore
//   validates values, not key sets, and a caller constructing an event
//   directly gets the same value rules without the envelope shape check.
// - The `ignorable` member is a `Bool` (see `types.mbt`), so "explicit false"
//   is rejected by `decode_row` over raw JSON and unrepresentable afterwards.
// - `assertReleasedV3Header` validated the released-v2 field set through
//   `assertReleasedV2Header`; that helper lives in the v1-to-v2 edge and is
//   not part of this stage, so the same rules are spelled out here (id string,
//   non-negative counts, boolean lineage, string optionals, `subagent` origin,
//   absolute `cwd`).
// - `assertReleasedPayloadSemantics` (`session-format-v0-to-v1`,
//   `payload-validation.ts`, 1062 lines) is outside this stage's 491-line
//   source budget. What the v3 reader itself consumes is ported: content-block
//   kinds, file attachments, the message source vocabulary, the `system/message`
//   shape, and the two canonical-payload rules. The per-event `data` member
//   inventories and the per-source-kind field rules are deferred to the stage
//   that migrates these payloads (`session-format-v3-to-v4` actually rewrites
//   them); until then an admitted event's `data` is validated by the rules
//   above plus `assert_event_payload`.
// - `restoreReleasedV3Artifact` continues into
//   `restoreReleasedV2Artifact(...)` for the released relationship engine.
//   This stage ports the protected-system-head and compaction-shadow rules the
//   v3 loop owns; the v2 relationship pass (turn/step nesting, tool lifecycle,
//   surface coverage) is not part of the 491-line source and is not ported
//   here. The function name is kept so its callers do not change when that
//   pass lands.
// - `node:path`'s `isAbsolute` is replaced by the POSIX/Windows/UNC rule the
//   plan fixes for this port. The helper is private here and becomes
//   `paths.mbt`'s public `is_absolute_path` in the stage that also validates
//   child-session paths.

///|
/// Audited surface event names; all other admitted events are log-only.
/// Source: `payload.ts:6` `SURFACE_TYPES`.
let surface_type_names : Array[String] = [
  "system/message", "user/message", "assistant/message", "tool/result",
]

///|
/// The released v2 event vocabulary. `assertV3Event` treats a type in this set
/// (or in the installed vocabulary, or in the surface/PTC/feedback sets) as a
/// known envelope with a strict optional-member set; every other type is
/// opaque extension metadata.
/// Source: `RELEASED_V2_EVENT_DISPOSITIONS` in
/// `session-format-v1-to-v2/src/dispositions.ts`.
let released_v2_event_type_names : Array[String] = [
  "agent-preset/selected", "agent/inbox/spliced", "approval/asked", "approval/decided",
  "approval/policy", "assistant/chunk", "assistant/message", "command/done", "command/run",
  "compaction/end", "compaction/prune", "compaction/start", "compaction/summary",
  "feedback/record", "goal/change", "hook/invoked", "hook/result", "llm/retry", "llm/retry-started",
  "model/selection", "permission/preset", "plan/mode", "request/context", "request/header",
  "sandbox/mode", "schedule/change", "session-log-deepseek/delivery-accepted", "session/end-seed",
  "session/title", "session/title-llm-request", "step/end", "step/start", "subagent/descriptor",
  "subagent/model-selection-policy", "team/member", "team/message/delivered", "team/message/queued",
  "team/task", "todo/write", "tool-workflow/agent-end", "tool-workflow/agent-start",
  "tool-workflow/run-end", "tool-workflow/run-start", "tool/call", "tool/code-dispatch",
  "tool/code-dispatch-start", "tool/result", "turn/end", "turn/start", "user/message",
  "web/deepseek-search-llm-request",
]

///|
/// Message content kinds this port can classify.
/// Source: `payload.ts:133` `CONTENT_KINDS`.
let content_kind_names : Array[String] = [
  "text", "reasoning", "image", "file", "tool-call", "tool-result",
]

///|
/// Message source kinds this port can classify.
/// Source: `payload.ts:7` `SOURCE_KINDS`.
let source_kind_names : Array[String] = [
  "user", "plugin", "model", "tool", "agent-instructions", "session-reference", "team-message",
  "goal", "skill-invocation", "skill-catalog", "coordinator", "subagent-report",
  "subagent-settled", "webhook", "agent-message",
]

///|
/// No additional admitted members.
let no_optional_fields : Array[String] = []

///|
/// Whether the type is a model-visible surface event.
fn is_surface_type(type_name : String) -> Bool {
  surface_type_names.contains(type_name)
}

///|
/// Whether the type belongs to the obsolete v3 PTC namespace.
fn is_obsolete_ptc_type(type_name : String) -> Bool {
  type_name == "tool/code-dispatch-start" || type_name == "tool/code-dispatch"
}

///|
/// Whether the envelope is known to this build.
/// Source: `payload.ts:341` `known`.
fn is_known_event_type(
  type_name : String,
  known_event_types : Array[String],
) -> Bool {
  !is_obsolete_ptc_type(type_name) &&
  (
    is_surface_type(type_name) ||
    released_v2_event_type_names.contains(type_name) ||
    type_name == "tool/ptc-dispatch-start" ||
    type_name == "tool/ptc-dispatch" ||
    type_name == "feedback/message-put" ||
    type_name == "feedback/message-delete" ||
    known_event_types.contains(type_name)
  )
}

///|
/// The vocabulary understood by the installed runtime.
fn installed_event_types() -> Array[String] {
  @session.known_session_event_types()
}

// ---------------------------------------------------------------------------
// Physical header

///|
/// Validate one logical v3 header.
/// Source: `validation.ts:15` `assertReleasedV3Header`.
pub fn assert_released_v3_header(
  header : SessionFormatHeader,
) -> Result[Unit, SessionFormatError] {
  Ok(assert_released_v3_header_raise(header)) catch {
    error => Err(error)
  }
}

///|
/// The raising body of `assert_released_v3_header`.
fn assert_released_v3_header_raise(
  header : SessionFormatHeader,
) -> Unit raise SessionFormatError {
  if header.version != 3 {
    raise Invalid("expected format v3 header")
  }
  if header.created_at < 0 {
    raise Invalid(
      "format v3 header createdAt must be a non-negative safe integer",
    )
  }
  if header.delegation_depth < 0 {
    raise Invalid(
      "format v3 header delegationDepth must be a non-negative safe integer",
    )
  }
  match header.cwd {
    Some(value) =>
      if value.length() == 0 || !is_absolute_path(value) {
        raise Invalid("format v3 header cwd must be absolute")
      }
    None => ()
  }
  match header.origin {
    Some(value) =>
      if value != "subagent" {
        raise Invalid("format v3 header origin must be \"subagent\"")
      }
    None => ()
  }
}

///|
/// Whether a path is absolute.
///
/// Source: Node's `path.isAbsolute`. The port takes the same platform-neutral
/// subset as `session/session.mbt` (a leading `/` or `\`, or a drive-letter
/// prefix), so a durable `cwd` accepted by one package is accepted by the
/// other. The fuller UNC spelling is `paths.mbt`'s job in the stage that also
/// resolves child-session paths.
fn is_absolute_path(path : String) -> Bool {
  if path.has_prefix("/") || path.has_prefix("\\") {
    return true
  }
  match (path.get_char(0), path.get_char(1), path.get_char(2)) {
    (Some(letter), Some(':'), Some(separator)) =>
      is_ascii_letter(letter) && (separator == '\\' || separator == '/')
    _ => false
  }
}

///|
/// Whether a character is an ASCII letter, the drive-letter rule above.
fn is_ascii_letter(value : Char) -> Bool {
  (value >= 'a' && value <= 'z') || (value >= 'A' && value <= 'Z')
}

// ---------------------------------------------------------------------------
// Event envelopes

///|
/// Validate one decoded logical v3 event without interpreting plugin-owned
/// payloads or log relationships.
/// Source: `payload.ts:333` `assertV3Event`.
pub fn assert_v3_event(
  event : SessionFormatEvent,
  known_event_types? : Array[String],
) -> Result[Unit, SessionFormatError] {
  Ok(assert_v3_event_raise(event, known_event_types)) catch {
    error => Err(error)
  }
}

///|
/// The raising body of `assert_v3_event`.
fn assert_v3_event_raise(
  event : SessionFormatEvent,
  known_event_types : Array[String]?,
) -> Unit raise SessionFormatError {
  let subject = "format v3 " + event.type_ + " at seq " + event.seq.to_string()
  let known = match known_event_types {
    Some(types) => is_known_event_type(event.type_, types)
    None => is_known_event_type(event.type_, installed_event_types())
  }
  // `opaque` relaxation is structural in TS: an unclassified envelope admits
  // `surfaceOp` / `sourceEventSeqs` members. The port's envelope has no
  // per-type optional set, so the flag only documents the decision.
  let _ = !known
  if event.seq < 0 {
    raise Invalid(subject + " seq must be a non-negative safe integer")
  }
  if is_surface_type(event.type_) {
    match event.surface_op {
      None => raise Invalid(subject + " requires a surfaceOp marker")
      Some(Replace(start_seq~, end_seq~)) => {
        if start_seq < 0 {
          raise Invalid(
            subject + " surfaceOp startSeq must be a non-negative safe integer",
          )
        }
        if end_seq < 0 {
          raise Invalid(
            subject + " surfaceOp endSeq must be a non-negative safe integer",
          )
        }
        if start_seq >= event.seq || end_seq >= event.seq {
          raise Invalid(
            subject + " replacement endpoints must reference earlier events",
          )
        }
      }
      Some(Append) => ()
    }
    if event.type_ == "assistant/message" && event.source_event_seqs is Some(_) {
      raise Invalid(
        subject + " embeds its stream and cannot carry sourceEventSeqs",
      )
    }
    match event.source_event_seqs {
      Some(seqs) => {
        if seqs.length() == 0 {
          raise Invalid(subject + " sourceEventSeqs must be a non-empty array")
        }
        let seen : Array[Int] = []
        let mut previous : Int? = None
        for seq in seqs {
          if seq < 0 {
            raise Invalid(
              subject +
              " sourceEventSeqs member must be a non-negative safe integer",
            )
          }
          if seq >= event.seq || seen.contains(seq) {
            raise Invalid(
              subject + " sourceEventSeqs must be unique earlier seqs",
            )
          }
          match previous {
            Some(last) =>
              if seq <= last {
                raise Invalid(
                  subject + " sourceEventSeqs must be strictly increasing",
                )
              }
            None => ()
          }
          previous = Some(seq)
          seen.push(seq)
        }
      }
      None => ()
    }
  }
  let row : Map[String, Json] = {
    "type": Json::string(event.type_),
    "seq": json_int(event.seq),
    "data": event.data,
  }
  assert_v3_structural_row_json(Json::object(row))
  assert_canonical_payload_json(Json::object(row))
}

///|
/// Refuse obsolete required PTC tags without interpreting native extension
/// payloads.
/// Source: `validation.ts:97` `assertV3EventAdmission`.
pub fn assert_v3_event_admission(
  event : SessionFormatEvent,
) -> Result[Unit, SessionFormatError] {
  Ok(assert_v3_event_admission_raise(event)) catch {
    error => Err(error)
  }
}

///|
/// The raising body of `assert_v3_event_admission`.
fn assert_v3_event_admission_raise(
  event : SessionFormatEvent,
) -> Unit raise SessionFormatError {
  if is_obsolete_ptc_type(event.type_) && !event.ignorable {
    raise Unsupported(
      "format v3 contains unknown event type " +
      json_quote(event.type_) +
      " at seq " +
      event.seq.to_string(),
    )
  }
}

// ---------------------------------------------------------------------------
// Structural rows and canonical payloads

///|
/// Reject v3 structural payload violations even beyond a recoverable
/// physical-row failure.
/// Source: `payload.ts:281` `assertV3StructuralRow`.
pub fn assert_v3_structural_row(row : Json) -> Result[Unit, SessionFormatError] {
  Ok(assert_v3_structural_row_json(row)) catch {
    error => Err(error)
  }
}

///|
/// The raising body of `assert_v3_structural_row`. Non-object rows are left to
/// the physical decoder, which reports them against their row index.
fn assert_v3_structural_row_json(row : Json) -> Unit raise SessionFormatError {
  let entries = match row {
    Object(entries) => entries
    _ => return
  }
  match entries.get("type") {
    Some(String("request/header")) => {
      let data = json_record(
        entries.get("data").unwrap_or(Json::null()),
        "request/header data",
      )
      let header = json_record(
        data.get("header").unwrap_or(Json::null()),
        "request header",
      )
      if header.contains("system") {
        raise Unsupported(
          "format v3 request/header rejects retired header.system",
        )
      }
    }
    Some(String("system/message")) => {
      let data = json_record(
        entries.get("data").unwrap_or(Json::null()),
        "system/message data",
      )
      assert_system_raise(data)
    }
    _ => ()
  }
}

///|
/// The raising body of the v3 canonical payload rules.
/// Source: `payload.ts:377` `assertCanonicalPayload`.
fn assert_canonical_payload_json(row : Json) -> Unit raise SessionFormatError {
  let entries = match row {
    Object(entries) => entries
    _ => return
  }
  let type_name = match entries.get("type") {
    Some(String(name)) => name
    _ => return
  }
  let seq = match entries.get("seq") {
    Some(Number(value, ..)) => value.to_int()
    _ => 0
  }
  let subject = "format v3 " + type_name + " at seq " + seq.to_string()
  let data = json_record(
    entries.get("data").unwrap_or(Json::null()),
    subject + " data",
  )
  if type_name == "request/header" {
    let header = json_record(
      data.get("header").unwrap_or(Json::null()),
      subject + " header",
    )
    match header.get("tools") {
      Some(Array(tools)) =>
        if tools.length() == 0 {
          raise Invalid(
            subject + " empty optional header fields must be omitted",
          )
        }
      _ => ()
    }
    match header.get("adapterDefaults") {
      Some(Object(defaults)) =>
        if defaults.is_empty() {
          raise Invalid(
            subject + " empty optional header fields must be omitted",
          )
        }
      _ => ()
    }
  }
  if type_name != "tool/result" {
    return
  }
  if data.get("error") is None {
    return
  }
  let message = json_record(
    data.get("message").unwrap_or(Json::null()),
    subject + " message",
  )
  let content = match message.get("content") {
    Some(Array(content)) => content
    _ =>
      raise Invalid(
        subject + " carries error metadata for a non-error tool result",
      )
  }
  if content.length() != 1 {
    raise Invalid(
      subject + " carries error metadata for a non-error tool result",
    )
  }
  let block = json_record(content[0], subject + " tool result block")
  let is_error = match block.get("isError") {
    Some(True) => true
    _ => false
  }
  let is_tool_result = match block.get("type") {
    Some(String("tool-result")) => true
    _ => false
  }
  if !is_tool_result || !is_error {
    raise Invalid(
      subject + " carries error metadata for a non-error tool result",
    )
  }
}

///|
/// Validate one system message's structural payload.
/// Source: `payload.ts:301` `assertSystem`.
fn assert_system_raise(
  data : Map[String, Json],
) -> Unit raise SessionFormatError {
  exact_keys(
    data,
    ["turn", "step", "message"],
    no_optional_fields,
    "system/message data",
  )
  for coordinate in ["turn", "step"] {
    let value = session_format_count(
      data.get(coordinate).unwrap_or(Json::null()),
      coordinate,
    )
    if value == 0 {
      raise Invalid(coordinate + " must be positive")
    }
  }
  let message = json_record(
    data.get("message").unwrap_or(Json::null()),
    "system message",
  )
  exact_keys(
    message,
    ["id", "role", "source", "content"],
    no_optional_fields,
    "system message",
  )
  let id = match message.get("id") {
    Some(String(id)) => id
    _ => ""
  }
  let role = match message.get("role") {
    Some(String(role)) => role
    _ => ""
  }
  if id.length() == 0 || role != "system" {
    raise Invalid("system message requires an id and system role")
  }
  let source = json_record(
    message.get("source").unwrap_or(Json::null()),
    "system source",
  )
  let plugin = match source.get("plugin") {
    Some(String(plugin)) => plugin
    _ => ""
  }
  let kind = match source.get("kind") {
    Some(String(kind)) => kind
    _ => ""
  }
  if kind != "plugin" || plugin.length() == 0 {
    raise Invalid("system message requires plugin source")
  }
  assert_content_kinds(
    message.get("content").unwrap_or(Json::null()),
    "system message content",
  )
}

// ---------------------------------------------------------------------------
// Content and source admission

///|
/// Validate a message's content blocks and its source classification.
/// Source: `payload.ts:191` `assertOwnedContent` and `:126` `assertSource`;
/// the v2-to-v3 migration calls both before transforming a payload.
pub fn assert_event_payload(
  event : SessionFormatEvent,
) -> Result[Unit, SessionFormatError] {
  Ok(assert_event_payload_raise(event)) catch {
    error => Err(error)
  }
}

///|
/// The raising body of `assert_event_payload`.
fn assert_event_payload_raise(
  event : SessionFormatEvent,
) -> Unit raise SessionFormatError {
  let data = json_record(
    event.data,
    event.type_ + " " + event.seq.to_string() + " data",
  )
  assert_owned_content_raise(event, data)
  if event.type_ == "user/message" {
    assert_source_raise(data)
  }
  if event.type_ == "assistant/message" || event.type_ == "tool/result" {
    assert_source_raise(
      json_record(data.get("message").unwrap_or(Json::null()), "message"),
    )
  }
  if event.type_ == "tool/result" {
    let error = match data.get("error") {
      Some(Object(error)) => Some(error)
      _ => None
    }
    match error {
      Some(error) =>
        if matches_code(error, "TOOL_NOT_STARTED") {
          let message = json_record(
            data.get("message").unwrap_or(Json::null()),
            "tool result message",
          )
          let source = json_record(
            message.get("source").unwrap_or(Json::null()),
            "tool result source",
          )
          let id = message.get("id")
          let call_id = source.get("callId")
          if !is_repair_identity(id, call_id) {
            raise Invalid(
              "TOOL_NOT_STARTED repair requires its canonical historical message id",
            )
          }
        }
      None => ()
    }
  }
  if event.type_ == "agent/inbox/spliced" ||
    event.type_ == "session/title-llm-request" {
    let field = if event.type_ == "agent/inbox/spliced" {
      "inserted"
    } else {
      "messages"
    }
    let messages = match data.get(field) {
      Some(Array(messages)) => messages
      _ => raise Invalid(field + " must be an array")
    }
    for message in messages {
      assert_source_raise(json_record(message, field + " message"))
    }
  }
}

///|
/// Source: `payload.ts:191` `assertOwnedContent`.
fn assert_owned_content_raise(
  event : SessionFormatEvent,
  data : Map[String, Json],
) -> Unit raise SessionFormatError {
  let label = "format v2 " +
    event.type_ +
    " at seq " +
    event.seq.to_string() +
    " data"
  match event.type_ {
    "user/message" | "tool/code-dispatch" =>
      assert_content_kinds(
        data.get("content").unwrap_or(Json::null()),
        label + ".content",
      )
    "assistant/message" | "tool/result" | "team/message/queued" => {
      let message = json_record(
        data.get("message").unwrap_or(Json::null()),
        label + ".message",
      )
      assert_content_kinds(
        message.get("content").unwrap_or(Json::null()),
        label + ".message.content",
      )
    }
    "agent/inbox/spliced" | "session/title-llm-request" => {
      let field = if event.type_ == "agent/inbox/spliced" {
        "inserted"
      } else {
        "messages"
      }
      let messages = match data.get(field) {
        Some(Array(messages)) => messages
        _ => raise Invalid(label + "." + field + ": content must be an array")
      }
      for index, value in messages {
        let path = label + "." + field + "[" + index.to_string() + "]"
        let message = json_record(value, path)
        assert_content_kinds(
          message.get("content").unwrap_or(Json::null()),
          path + ".content",
        )
      }
    }
    "compaction/summary" => {
      assert_content_kinds(
        data.get("summary").unwrap_or(Json::null()),
        label + ".summary",
      )
      match data.get("rawOutput") {
        Some(value) => assert_content_kinds(value, label + ".rawOutput")
        None => ()
      }
    }
    _ => ()
  }
  if event.type_ == "assistant/message" || event.type_ == "assistant/attempt" {
    let stream = match data.get("stream") {
      Some(Array(stream)) => stream
      _ => raise Invalid(label + ".stream: content must be an array")
    }
    for index, value in stream {
      let path = label + ".stream[" + index.to_string() + "]"
      let entry = json_record(value, path)
      let is_chunk = match entry.get("type") {
        Some(String("chunk")) => true
        _ => false
      }
      // Only raw chunks carry blocks; packed deltas and other chunk payloads
      // remain opaque.
      if !is_chunk {
        continue
      }
      let chunk = json_record(
        entry.get("chunk").unwrap_or(Json::null()),
        path + ".chunk",
      )
      match chunk.get("type") {
        Some(String("block-end")) =>
          assert_content_block(
            chunk.get("block").unwrap_or(Json::null()),
            path + ".chunk.block",
          )
        Some(String("block-start")) =>
          assert_content_kind(
            chunk.get("blockType").unwrap_or(Json::null()),
            path + ".chunk.blockType",
          )
        _ => ()
      }
    }
  }
}

///|
/// Source: `payload.ts:246` `assertContentKinds`.
fn assert_content_kinds(
  value : Json,
  label : String,
) -> Unit raise SessionFormatError {
  let content = match value {
    Array(content) => content
    _ => raise Invalid(label + ": content must be an array")
  }
  for index, block in content {
    assert_content_block(block, label + "[" + index.to_string() + "]")
  }
}

///|
/// Source: `payload.ts:254` `assertContentBlock`.
fn assert_content_block(
  value : Json,
  label : String,
) -> Unit raise SessionFormatError {
  let block = json_record(value, label)
  let kind = match block.get("type") {
    Some(String(kind)) => kind
    _ => ""
  }
  assert_content_kind(Json::string(kind), label)
  if kind == "tool-result" {
    match block.get("content") {
      Some(Array(content)) =>
        assert_content_kinds(Json::array(content), label + ".content")
      _ =>
        raise Invalid(
          label +
          ".content: invalid message content kind \"tool-result\": content must be an array",
        )
    }
  }
  if kind == "file" {
    exact_keys(
      block,
      ["type", "attachment"],
      no_optional_fields,
      label + " kind \"file\"",
    )
    let attachment = json_record(
      block.get("attachment").unwrap_or(Json::null()),
      label + " kind \"file\" attachment",
    )
    exact_keys(
      attachment,
      ["attachmentId", "name", "bytes"],
      no_optional_fields,
      label + " kind \"file\" attachment",
    )
    let attachment_id = match attachment.get("attachmentId") {
      Some(String(id)) => id
      _ => ""
    }
    let has_name = attachment.get("name") is Some(String(_))
    if attachment_id.length() == 0 || !has_name {
      raise Invalid(
        label + " kind \"file\": file attachment requires attachmentId and name",
      )
    }
    let _ = session_format_count(
      attachment.get("bytes").unwrap_or(Json::null()),
      label + " kind \"file\" attachment bytes",
    )
  }
}

///|
/// Source: `payload.ts:242` `assertContentKind`.
fn assert_content_kind(
  kind : Json,
  label : String,
) -> Unit raise SessionFormatError {
  match kind {
    String(name) =>
      if content_kind_names.contains(name) {
        ()
      } else {
        raise Unsupported(
          label +
          ": cannot safely transform unclassified message content kind " +
          json_quote(name),
        )
      }
    _ =>
      raise Unsupported(
        label +
        ": cannot safely transform unclassified message content kind " +
        json_quote_json(kind),
      )
  }
}

///|
/// Source: `payload.ts:126` `assertSource`.
fn assert_source_raise(
  message : Map[String, Json],
) -> Unit raise SessionFormatError {
  let source = json_record(
    message.get("source").unwrap_or(Json::null()),
    "message source",
  )
  let kind = match source.get("kind") {
    Some(String(kind)) => kind
    _ => ""
  }
  if !source_kind_names.contains(kind) {
    raise Unsupported("cannot safely transform unclassified message source")
  }
  if kind == "agent-message" {
    exact_keys(
      source,
      ["kind", "form", "senderSessionId"],
      [],
      "agent-message source",
    )
    let form = match source.get("form") {
      Some(String(form)) => form
      _ => ""
    }
    let sender = match source.get("senderSessionId") {
      Some(String(sender)) => sender
      _ => ""
    }
    if form != "relay" || sender.length() == 0 {
      raise Invalid(
        "agent-message source requires relay form and senderSessionId",
      )
    }
  }
}

///|
/// Whether a tool error carries the named code.
fn matches_code(error : Map[String, Json], code : String) -> Bool {
  match error.get("code") {
    Some(String(value)) => value == code
    _ => false
  }
}

///|
/// Recognize stable generated repair IDs without interpreting their historical
/// suffix as a current coordinate.
/// Source: `payload.ts:110` `isRepairIdentity`.
fn is_repair_identity(id : Json?, call_id : Json?) -> Bool {
  let call_id = match call_id {
    Some(String(call_id)) => call_id
    _ => return false
  }
  let id = match id {
    Some(String(id)) => id
    _ => return false
  }
  let prefix = "interrupted-tool-result-" + call_id + "-"
  if !id.has_prefix(prefix) {
    return false
  }
  let suffix = id[prefix.length():].to_owned()
  if suffix.length() == 0 {
    return false
  }
  if suffix.length() > 1 && suffix[:1].to_owned() == "0" {
    return false
  }
  for index, character in suffix {
    let _ = index
    if character < '0' || character > '9' {
      return false
    }
  }
  true
}

// ---------------------------------------------------------------------------
// Artifact restoration and protected head relationships

///|
/// Validate system ownership and protected-head operations over a detached v3
/// artifact.
/// Source: `validation.ts:32` `restoreReleasedV3Artifact` (the v3 loop).
pub fn restore_released_v3_artifact(
  artifact : SessionFormatArtifact,
  known_event_types? : Array[String],
) -> Result[SessionFormatArtifact, SessionFormatError] {
  Ok(restore_released_v3_artifact_raise(artifact, known_event_types)) catch {
    error => Err(error)
  }
}

///|
/// The raising body of `restore_released_v3_artifact`.
fn restore_released_v3_artifact_raise(
  artifact : SessionFormatArtifact,
  known_event_types : Array[String]?,
) -> SessionFormatArtifact raise SessionFormatError {
  let known = match known_event_types {
    Some(types) => types
    None => installed_event_types()
  }
  assert_released_v3_header_raise(artifact.header)
  if artifact.inherited_event_count < 0 {
    raise Invalid(
      "format v3 inherited event count must be a non-negative safe integer",
    )
  }
  if artifact.inherited_event_count > artifact.events.length() {
    raise Invalid("format v3 inherited event count exceeds its events")
  }
  if !artifact.header.is_seeded && artifact.inherited_event_count != 0 {
    raise Invalid("unseeded format v3 Session has inherited events")
  }
  let mut open_step : (Json?, Json?)? = None
  let mut head : Int? = None
  let mut has_surface = false
  for event in artifact.events {
    assert_v3_event_admission_raise(event)
    assert_v3_event_raise(event, Some(known))
    let is_system = event.type_ == "system/message"
    if event.type_ == "step/start" {
      let data = json_record(event.data, event.type_)
      open_step = Some((data.get("turn"), data.get("step")))
    } else if event.type_ == "step/end" || event.type_ == "turn/end" {
      open_step = None
    }
    if is_system {
      let data = json_record(event.data, "system/message")
      let matches_open_step = match open_step {
        Some((turn, step)) =>
          turn == data.get("turn") && step == data.get("step")
        None => false
      }
      if !matches_open_step {
        raise Invalid("system/message does not match an open step")
      }
      if has_surface && head is None {
        raise Invalid("system/message requires a protected first surface head")
      }
      match event.surface_op {
        Some(Append) => if !has_surface { head = Some(event.seq) }
        Some(Replace(start_seq~, end_seq~)) =>
          match head {
            Some(current) =>
              if start_seq == current || end_seq == current {
                if start_seq != current || end_seq != current {
                  raise Invalid(
                    "system/message must replace exactly the current system head",
                  )
                }
                head = Some(event.seq)
              }
            None => ()
          }
        None => ()
      }
    } else if is_surface_type(event.type_) {
      // Every surface event carries a marker by the time it reaches here; a
      // replacement must not shadow the protected head.
      match event.surface_op {
        Some(Replace(start_seq~, end_seq~)) =>
          match head {
            Some(current) =>
              if start_seq == current || end_seq == current {
                raise Invalid(
                  "surface replacement cannot shadow the protected system head",
                )
              }
            None => ()
          }
        _ => ()
      }
    }
    if event.type_ == "compaction/prune" || event.type_ == "compaction/summary" {
      let data = json_record(event.data, event.type_)
      match head {
        Some(current) =>
          match data.get("shadowedSeqs") {
            Some(Array(seqs)) =>
              for seq in seqs {
                if seq == json_int(current) {
                  raise Invalid(
                    "compaction cannot shadow the protected system head",
                  )
                }
              }
            _ => ()
          }
        None => ()
      }
    }
    if is_surface_type(event.type_) {
      has_surface = true
    }
  }
  artifact
}

// ---------------------------------------------------------------------------
// Diagnostics

///|
/// A JSON string literal for one string value, matching `JSON.stringify`.
fn json_quote(value : String) -> String {
  let buffer = StringBuilder()
  buffer.write_char('"')
  for character in value.iter() {
    match character {
      '"' => buffer.write_string("\\\"")
      '\\' => buffer.write_string("\\\\")
      '\n' => buffer.write_string("\\n")
      '\r' => buffer.write_string("\\r")
      '\t' => buffer.write_string("\\t")
      _ => buffer.write_char(character)
    }
  }
  buffer.write_char('"')
  buffer.to_string()
}

///|
/// A stringified JSON value for a diagnostic message.
fn json_quote_json(value : Json) -> String {
  match value {
    String(text) => json_quote(text)
    _ => value.stringify()
  }
}
