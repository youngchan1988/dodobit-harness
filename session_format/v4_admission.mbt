// Native format v4 admission: header, row, message, and artifact validation.
//
// Ported from deepseek-harness
// `packages/session/session-format-v3-to-v4/src/{validation.ts,developer.ts,retired-syntax.ts,system-message.ts,fork-result.ts,tool-role.ts,message-sources.ts,codec.ts,testing/validation.ts}`
// (130 + 113 + 75 + 73 + 40 + 112 + 42 + 75 + 15 lines).
//
// Deviations from the TS source, all deliberate:
// - Every entry point returns `Result[_, SessionFormatError]`; the TS functions
//   throw. The raising bodies are private and shared by the public wrappers,
//   so a caller never has to unwrap and re-raise.
// - `assertReleasedV4Header` takes a decoded `SessionFormatHeader` rather than
//   `unknown`. The physical row is where the strict member set is enforced
//   (`decode_v4_header`), exactly as the v3 header rules are split in this
//   package; an unknown member cannot survive into the closed port record.
// - The row-shaped validators (`retired syntax`, `system message fields`,
//   `fork result`, `source row admission`) take the raw `Json` row, because
//   their whole point is to run before physical decoding can classify or drop
//   a malformed row. Logical-event callers pass `row_json_of_event`.
// - `assertV4DeveloperData`'s discriminated payload readers are split into
//   small raising helpers here; the accepted values and rejection texts are
//   the TS ones.
// - TS's `Set<string>` event vocabularies are the repository's ordered
//   `Array[String]` + `contains`, matching `known_event_types.mbt`.
// - `validateDeliveryAccepted` is `validate_delivery_accepted`, returning
//   `String?`; `undefined` is `None`.
// - The v4 codec is `codec_v4.mbt`: it wraps the released physical codec this
//   package already ports, and this file supplies the admission it applies.

///|
/// The physical header members v4 requires.
///
/// `validation.ts:20` lists the LOGICAL members (`version`, `id`, …); the
/// physical row additionally carries the framing `type` member every released
/// writer emits, which is what this decoder checks.
let v4_header_required_fields : Array[String] = [
  "type", "version", "id", "createdAt", "isSeeded", "delegationDepth",
]

///|
/// The physical header members v4 admits.
/// Source: `validation.ts:21` `allowed`.
let v4_header_optional_fields : Array[String] = [
  "cwd", "parentSession", "origin", "agentPreset",
]

// ---------------------------------------------------------------------------
// Header

///|
/// Validate the exact native v4 logical header.
/// Source: `validation.ts:16` `assertReleasedV4Header`.
pub fn assert_released_v4_header(
  header : SessionFormatHeader,
) -> Result[Unit, SessionFormatError] {
  Ok(assert_released_v4_header_raise(header)) catch {
    error => Err(error)
  }
}

///|
/// The raising body of `assert_released_v4_header`.
fn assert_released_v4_header_raise(
  header : SessionFormatHeader,
) -> Unit raise SessionFormatError {
  if header.version != 4 {
    raise Invalid("expected format v4 header")
  }
  if header.created_at < 0 {
    raise Invalid(
      "format v4 header createdAt must be a non-negative safe integer",
    )
  }
  if header.delegation_depth < 0 {
    raise Invalid(
      "format v4 header delegationDepth must be a non-negative safe integer",
    )
  }
  match header.cwd {
    Some(value) =>
      if !is_absolute_path(value) {
        raise Invalid("format v4 header cwd must be absolute")
      }
    None => ()
  }
  match header.origin {
    Some(value) =>
      if value != "subagent" {
        raise Invalid("format v4 header origin must be \"subagent\"")
      }
    None => ()
  }
}

///|
/// Decode and validate one physical v4 header row.
/// Source: `codec.ts:15` `decodeHeader` over the released physical framing.
pub fn decode_v4_header(
  value : Json,
) -> Result[SessionFormatHeader, SessionFormatError] {
  Ok(decode_v4_header_raise(value)) catch {
    error => Err(error)
  }
}

///|
/// The raising body of `decode_v4_header`.
fn decode_v4_header_raise(
  value : Json,
) -> SessionFormatHeader raise SessionFormatError {
  let label = "format v4 physical header"
  let snapshot = snapshot_session_format_json(value, label)
  let record = json_record(snapshot, label)
  exact_keys(
    record, v4_header_required_fields, v4_header_optional_fields, label,
  )
  let type_name = session_format_string(
    record.get("type").unwrap_or(Json::null()),
    label + " type",
  )
  let version = session_format_count(
    record.get("version").unwrap_or(Json::null()),
    label + " version",
  )
  if type_name != "session" || version != 4 {
    raise Invalid("expected format v4 physical header")
  }
  let id = session_format_string(
    record.get("id").unwrap_or(Json::null()),
    label + " id",
  )
  let created_at = session_format_count(
    record.get("createdAt").unwrap_or(Json::null()),
    "format v4 header createdAt",
  )
  let delegation_depth = session_format_count(
    record.get("delegationDepth").unwrap_or(Json::null()),
    "format v4 header delegationDepth",
  )
  let is_seeded = match record.get("isSeeded") {
    Some(True) => true
    Some(False) => false
    _ => raise Invalid("format v4 header isSeeded must be boolean")
  }
  let cwd = v4_optional_header_string(record, "cwd")
  let parent_session = v4_optional_header_string(record, "parentSession")
  let agent_preset = v4_optional_header_string(record, "agentPreset")
  let origin = v4_optional_header_string(record, "origin")
  let header : SessionFormatHeader = {
    version: 4,
    id,
    created_at,
    cwd,
    parent_session,
    is_seeded,
    origin,
    delegation_depth,
    agent_preset,
  }
  assert_released_v4_header_raise(header)
  header
}

///|
/// An optional header string member, rejecting a present non-string value with
/// the v4 diagnostic the TS validator produces.
fn v4_optional_header_string(
  record : Map[String, Json],
  key : String,
) -> String? raise SessionFormatError {
  match record.get(key) {
    None => None
    Some(String(value)) => Some(value)
    Some(_) => raise Invalid("format v4 header " + key + " must be a string")
  }
}

///|
/// Encode one logical v4 header into its physical row.
/// Source: `codec.ts:47` `encodeHeader`.
pub fn encode_v4_header(
  header : SessionFormatHeader,
  inherited_event_count : Int,
) -> Result[Json, SessionFormatError] {
  Ok(encode_v4_header_raise(header, inherited_event_count)) catch {
    error => Err(error)
  }
}

///|
/// The raising body of `encode_v4_header`.
///
/// The released framing is the v3 writer's, so the header is validated as v4
/// and then encoded under its v3 spelling; only the emitted `version` member
/// carries 4. The inherited-cut rules are the shared ones the encoder already
/// enforces.
fn encode_v4_header_raise(
  header : SessionFormatHeader,
  inherited_event_count : Int,
) -> Json raise SessionFormatError {
  assert_released_v4_header_raise(header)
  let physical = encode_header_raise(
    { ..header, version: 3, },
    inherited_event_count,
  )
  match physical {
    Object(fields) => {
      let encoded : Map[String, Json] = Map([])
      for key, value in fields {
        encoded[key] = value
      }
      encoded["version"] = json_int(4)
      Json::object(encoded)
    }
    _ => physical
  }
}

// ---------------------------------------------------------------------------
// Shared row helpers

///|
/// The physical row of one logical event, for the validators that run before
/// physical decoding. Source: the row shape `codec.ts:52` `encodeEvent` writes.
fn row_json_of_event(event : SessionFormatEvent) -> Json {
  let fields : Map[String, Json] = Map([])
  fields["type"] = Json::string(event.type_)
  fields["seq"] = json_int(event.seq)
  fields["time"] = json_int(event.time)
  fields["data"] = event.data
  if event.ignorable {
    fields["ignorable"] = Json::boolean(true)
  }
  match event.source_event_seqs {
    Some(seqs) => {
      let encoded : Array[Json] = []
      for seq in seqs {
        encoded.push(json_int(seq))
      }
      fields["sourceEventSeqs"] = Json::array(encoded)
    }
    None => ()
  }
  match event.surface_op {
    Some(Append) => fields["surfaceOp"] = Json::string("append")
    Some(Replace(start_seq~, end_seq~)) =>
      fields["surfaceOp"] = Json::object({
        "op": Json::string("replace"),
        "startSeq": json_int(start_seq),
        "endSeq": json_int(end_seq),
      })
    None => ()
  }
  Json::object(fields)
}

///|
/// The `type` member of one raw row, or the empty string when absent.
fn row_type(row : Map[String, Json]) -> String {
  match row.get("type") {
    Some(String(type_name)) => type_name
    _ => ""
  }
}

///|
/// The `seq` member of one raw row, or `0` when absent.
fn row_seq(row : Map[String, Json]) -> Int {
  match row.get("seq") {
    Some(Number(value, ..)) => value.to_int()
    _ => 0
  }
}

///|
/// Require an object value with a caller-supplied diagnostic.
fn v4_record(
  value : Json,
  subject : String,
) -> Map[String, Json] raise SessionFormatError {
  match json_object_or_none(value) {
    Some(record) => record
    None => raise Invalid(subject + " requires an object")
  }
}

///|
/// Require a nonempty string.
fn v4_text(value : Json, subject : String) -> String raise SessionFormatError {
  match value {
    String(text) =>
      if text.length() == 0 {
        raise Invalid(subject + " requires a nonempty string")
      } else {
        text
      }
    _ => raise Invalid(subject + " requires a nonempty string")
  }
}

///|
/// Require an array value.
fn v4_array(
  value : Json,
  subject : String,
) -> Array[Json] raise SessionFormatError {
  match value {
    Array(items) => items
    _ => raise Invalid(subject + " requires an array")
  }
}

///|
/// Require an earlier event coordinate.
/// Source: `relationships.ts:36` `earlier`.
fn v4_earlier(
  value : Json,
  seq : Int,
  subject : String,
) -> Int raise SessionFormatError {
  let coordinate = session_format_count(value, subject)
  if coordinate >= seq {
    raise Invalid(subject + " must name an earlier event")
  }
  coordinate
}

// ---------------------------------------------------------------------------
// Developer messages

///|
/// Reject a tool-change block outside a developer role, or an incomplete one.
/// Source: `developer.ts:6` `assertToolChange`.
fn assert_v4_tool_change_raise(
  block : Json,
  developer : Bool,
) -> Unit raise SessionFormatError {
  let fields = match json_object_or_none(block) {
    Some(fields) => fields
    None => return
  }
  let type_name = match fields.get("type") {
    Some(String(type_name)) => type_name
    _ => return
  }
  if type_name != "tool-addition" && type_name != "tool-removal" {
    return
  }
  if !developer {
    raise Invalid("format v4 " + type_name + " requires developer role")
  }
  match fields.get("toolName") {
    Some(String(name)) =>
      if name.length() == 0 {
        raise Invalid(
          "format v4 " + type_name + " requires a nonempty toolName",
        )
      }
    _ =>
      raise Invalid("format v4 " + type_name + " requires a nonempty toolName")
  }
  if type_name == "tool-addition" && fields.contains("tool") {
    raise Invalid("format v4 tool-addition must omit inline tool definitions")
  }
}

///|
/// Visit every block of one content array, when the value is an array.
/// Source: `developer.ts:21` `assertContent`.
fn assert_v4_content_raise(
  value : Json,
  developer? : Bool,
) -> Unit raise SessionFormatError {
  let developer = match developer {
    Some(developer) => developer
    None => false
  }
  match value {
    Array(blocks) =>
      for block in blocks {
        assert_v4_tool_change_raise(block, developer)
      }
    _ => ()
  }
}

///|
/// Validate a developer-role message's identity, content, and source.
/// Source: `developer.ts:26` `assertDeveloperMessage`.
fn assert_v4_developer_message_raise(
  message : Map[String, Json],
) -> Unit raise SessionFormatError {
  assert_v4_content_raise(
    message.get("content").unwrap_or(Json::null()),
    developer=true,
  )
  let source = match
    json_object_or_none(message.get("source").unwrap_or(Json::null())) {
    Some(source) => source
    None =>
      raise Invalid(
        "format v4 developer message requires id, role, content, and a producer-owned source",
      )
  }
  let id_ok = match message.get("id") {
    Some(String(id)) => id.length() != 0
    _ => false
  }
  let content_ok = message.get("content") is Some(Array(_))
  let kind = match source.get("kind") {
    Some(String(kind)) => Some(kind)
    _ => None
  }
  let source_ok = match kind {
    Some(kind) => kind.length() != 0 && kind != "plugin"
    None => false
  }
  if !id_ok || !content_ok || !source_ok {
    raise Invalid(
      "format v4 developer message requires id, role, content, and a producer-owned source",
    )
  }
}

///|
/// Refuse a developer role outside `developer/message`, and validate any tool
/// change block on an ordinary message's content.
/// Source: `developer.ts:36` `assertOrdinaryMessage`.
fn assert_v4_ordinary_message_raise(
  value : Json,
) -> Unit raise SessionFormatError {
  let fields = match json_object_or_none(value) {
    Some(fields) => fields
    None => return
  }
  if fields.get("role") is Some(String("developer")) {
    raise Invalid(
      "format v4 developer/message and developer role must occur together",
    )
  }
  assert_v4_content_raise(fields.get("content").unwrap_or(Json::null()))
}

///|
/// Validate native v4 developer messages, tool-change blocks, and deferred
/// tool schemas.
/// Source: `developer.ts:45` `assertV4DeveloperData`.
pub fn assert_v4_developer_data(
  event : SessionFormatEvent,
) -> Result[Unit, SessionFormatError] {
  Ok(assert_v4_developer_data_raise(event.type_, event.data)) catch {
    error => Err(error)
  }
}

///|
/// The raising body of `assert_v4_developer_data`, also used on a raw row.
fn assert_v4_developer_data_raise(
  type_name : String,
  data : Json,
) -> Unit raise SessionFormatError {
  let fields = match json_object_or_none(data) {
    Some(fields) => fields
    None => {
      if type_name == "developer/message" {
        raise Invalid("format v4 developer/message data must be an object")
      }
      return
    }
  }
  if type_name == "developer/message" {
    assert_v4_developer_event_raise(fields)
  } else {
    match type_name {
      "user/message" => assert_v4_ordinary_message_raise(data)
      "system/message" | "assistant/message" | "tool/result" =>
        assert_v4_ordinary_message_raise(
          fields.get("message").unwrap_or(Json::null()),
        )
      "agent/inbox/spliced" | "session/title-llm-request" => {
        let key = if type_name == "agent/inbox/spliced" {
          "inserted"
        } else {
          "messages"
        }
        match fields.get(key) {
          Some(Array(messages)) =>
            for message in messages {
              assert_v4_ordinary_message_raise(message)
            }
          _ => ()
        }
      }
      _ => ()
    }
  }
  if type_name == "compaction/summary" {
    assert_v4_content_raise(fields.get("summary").unwrap_or(Json::null()))
    assert_v4_content_raise(fields.get("rawOutput").unwrap_or(Json::null()))
  }
  if (type_name == "assistant/message" || type_name == "assistant/attempt") &&
    fields.get("stream") is Some(Array(_)) {
    assert_v4_stream_raise(fields)
  }
  if type_name == "request/header" {
    assert_v4_deferred_tools_raise(fields)
  }
}

///|
/// The `developer/message` payload rules.
/// Source: `developer.ts:52` the `developer/message` branch.
fn assert_v4_developer_event_raise(
  data : Map[String, Json],
) -> Unit raise SessionFormatError {
  let message = match
    json_object_or_none(data.get("message").unwrap_or(Json::null())) {
    Some(message) => message
    None =>
      raise Invalid(
        "format v4 developer/message requires turn, step, and a developer message",
      )
  }
  let role_is_developer = message.get("role") is Some(String("developer"))
  if !role_is_developer {
    raise Invalid(
      "format v4 developer/message requires turn, step, and a developer message",
    )
  }
  for field in ["turn", "step"] {
    if session_format_count(
        data.get(field).unwrap_or(Json::null()),
        "developer/message " + field,
      ) ==
      0 {
      raise Invalid("developer/message " + field + " must be positive")
    }
  }
  assert_v4_developer_message_raise(message)
  let has_additions = match message.get("content") {
    Some(Array(blocks)) => {
      let mut found = false
      for block in blocks {
        match json_object_or_none(block) {
          Some(block) =>
            if block.get("type") is Some(String("tool-addition")) {
              found = true
            }
          None => ()
        }
      }
      found
    }
    _ => false
  }
  if has_additions {
    let _ = session_format_count(
      data.get("headerSeq").unwrap_or(Json::null()),
      "developer/message headerSeq",
    )
  } else if data.contains("headerSeq") {
    raise Invalid(
      "format v4 developer/message must omit headerSeq without tool additions",
    )
  }
}

///|
/// Refuse retained tool-result wrappers inside an assistant stream, and accept
/// only a developer-role-produced tool-change block end.
/// Source: `developer.ts:90` the stream branch.
fn assert_v4_stream_raise(
  data : Map[String, Json],
) -> Unit raise SessionFormatError {
  let entries = match data.get("stream") {
    Some(Array(entries)) => entries
    _ => return
  }
  for entry in entries {
    let entry_fields = match json_object_or_none(entry) {
      Some(fields) => fields
      None => continue
    }
    if !(entry_fields.get("type") is Some(String("chunk"))) {
      continue
    }
    let chunk = match
      json_object_or_none(entry_fields.get("chunk").unwrap_or(Json::null())) {
      Some(chunk) => chunk
      None => continue
    }
    match chunk.get("type") {
      Some(String("block-end")) =>
        assert_v4_tool_change_raise(
          chunk.get("block").unwrap_or(Json::null()),
          false,
        )
      Some(String("block-start")) =>
        match chunk.get("blockType") {
          Some(String("tool-addition")) | Some(String("tool-removal")) =>
            raise Invalid("format v4 tool-change blocks require developer role")
          _ => ()
        }
      _ => ()
    }
  }
}

///|
/// `deferLoading` is a `true`-only marker on a request header's tool schema.
/// Source: `developer.ts:104` the `request/header` branch.
fn assert_v4_deferred_tools_raise(
  data : Map[String, Json],
) -> Unit raise SessionFormatError {
  let header = match
    json_object_or_none(data.get("header").unwrap_or(Json::null())) {
    Some(header) => header
    None => return
  }
  let tools = match header.get("tools") {
    Some(Array(tools)) => tools
    _ => return
  }
  for tool in tools {
    match json_object_or_none(tool) {
      Some(tool) =>
        if tool.contains("deferLoading") &&
          !(tool.get("deferLoading") is Some(True)) {
          raise Invalid("format v4 tool deferLoading must be true when present")
        }
      None => ()
    }
  }
}

// ---------------------------------------------------------------------------
// Retired syntax

///|
/// Refuse retired headers, PTC tags, and tool-result blocks in interpreted
/// content slots.
/// Source: `retired-syntax.ts:19` `assertV4RetiredSyntax`.
pub fn assert_v4_retired_syntax(row : Json) -> Result[Unit, SessionFormatError] {
  Ok(assert_v4_retired_syntax_raise(row)) catch {
    error => Err(error)
  }
}

///|
/// The raising body of `assert_v4_retired_syntax`.
fn assert_v4_retired_syntax_raise(row : Json) -> Unit raise SessionFormatError {
  let fields = match json_object_or_none(row) {
    Some(fields) => fields
    None => return
  }
  let type_name = row_type(fields)
  if (
      type_name == "tool/code-dispatch-start" ||
      type_name == "tool/code-dispatch"
    ) &&
    !(fields.get("ignorable") is Some(True)) {
    raise Unsupported("format v4 rejects retired event type " + type_name)
  }
  let data = fields.get("data").unwrap_or(Json::null())
  if type_name == "request/header" {
    let data_fields = match json_object_or_none(data) {
      Some(data_fields) => data_fields
      None =>
        raise Invalid(
          "format v4 request/header requires data and header objects",
        )
    }
    let header_ok = data_fields.get("header") is Some(Object(_))
    if !header_ok {
      raise Invalid("format v4 request/header requires data and header objects")
    }
    let header = match
      json_object_or_none(data_fields.get("header").unwrap_or(Json::null())) {
      Some(header) => header
      None => return
    }
    if header.contains("system") {
      raise Invalid("format v4 request/header rejects retired header.system")
    }
    return
  }
  let data_fields = match json_object_or_none(data) {
    Some(data_fields) => data_fields
    None => return
  }
  let subject = "format v4 " +
    type_name +
    " at seq " +
    row_seq(fields).to_string() +
    " content"
  match type_name {
    "user/message" =>
      assert_v4_content_blocks_raise(
        data_fields.get("content").unwrap_or(Json::null()),
        subject,
      )
    "developer/message" | "assistant/message" | "team/message/queued" =>
      assert_v4_message_content_raise(
        data_fields.get("message").unwrap_or(Json::null()),
        subject,
      )
    "agent/inbox/spliced" | "session/title-llm-request" => {
      let key = if type_name == "agent/inbox/spliced" {
        "inserted"
      } else {
        "messages"
      }
      match data_fields.get(key) {
        Some(Array(messages)) =>
          for message in messages {
            assert_v4_message_content_raise(message, subject)
          }
        _ => ()
      }
    }
    "compaction/summary" => {
      assert_v4_content_blocks_raise(
        data_fields.get("summary").unwrap_or(Json::null()),
        subject,
      )
      assert_v4_content_blocks_raise(
        data_fields.get("rawOutput").unwrap_or(Json::null()),
        subject,
      )
    }
    "tool/ptc-dispatch" =>
      assert_v4_content_blocks_raise(
        data_fields.get("content").unwrap_or(Json::null()),
        subject,
      )
    _ => ()
  }
  if type_name == "assistant/message" || type_name == "assistant/attempt" {
    assert_v4_retired_stream_raise(data_fields, subject)
  }
}

///|
/// Refuse a released `tool-result` block in one content array.
/// Source: `retired-syntax.ts:6` `assertBlock`.
fn assert_v4_content_blocks_raise(
  content : Json,
  subject : String,
) -> Unit raise SessionFormatError {
  match content {
    Array(blocks) =>
      for block in blocks {
        match json_object_or_none(block) {
          Some(block) =>
            if block.get("type") is Some(String("tool-result")) {
              raise Invalid(
                subject + " must not contain a released tool-result wrapper",
              )
            }
          None => ()
        }
      }
    _ => ()
  }
}

///|
/// Refuse a released `tool-result` block in one message's content.
/// Source: `retired-syntax.ts:14` `assertMessageContent`.
fn assert_v4_message_content_raise(
  message : Json,
  subject : String,
) -> Unit raise SessionFormatError {
  match json_object_or_none(message) {
    Some(fields) =>
      assert_v4_content_blocks_raise(
        fields.get("content").unwrap_or(Json::null()),
        subject,
      )
    None => ()
  }
}

///|
/// Refuse retired block wrappers in an assistant stream.
/// Source: `retired-syntax.ts:57` the stream branch.
fn assert_v4_retired_stream_raise(
  data : Map[String, Json],
  subject : String,
) -> Unit raise SessionFormatError {
  let entries = match data.get("stream") {
    Some(Array(entries)) => entries
    _ => return
  }
  for entry in entries {
    let entry_fields = match json_object_or_none(entry) {
      Some(fields) => fields
      None => continue
    }
    if !(entry_fields.get("type") is Some(String("chunk"))) {
      continue
    }
    let chunk = match
      json_object_or_none(entry_fields.get("chunk").unwrap_or(Json::null())) {
      Some(chunk) => chunk
      None => continue
    }
    match chunk.get("type") {
      Some(String("block-end")) =>
        assert_v4_content_blocks_raise(
          Json::array([chunk.get("block").unwrap_or(Json::null())]),
          subject,
        )
      Some(String("block-start")) =>
        if chunk.get("blockType") is Some(String("tool-result")) {
          raise Invalid(
            subject + " must not contain a released tool-result wrapper",
          )
        }
      _ => ()
    }
  }
}

// ---------------------------------------------------------------------------
// System messages

///|
/// Validate the system fields of one logical event or physical row.
/// Source: `system-message.ts:55` `assertV4SystemMessageFields`.
pub fn assert_v4_system_message_fields(
  row : Json,
) -> Result[Unit, SessionFormatError] {
  Ok(assert_v4_system_message_fields_raise(row)) catch {
    error => Err(error)
  }
}

///|
/// The raising body of `assert_v4_system_message_fields`.
fn assert_v4_system_message_fields_raise(
  row : Json,
) -> Unit raise SessionFormatError {
  let fields = match json_object_or_none(row) {
    Some(fields) => fields
    None => return
  }
  if row_type(fields) != "system/message" {
    return
  }
  let data = v4_record(
    fields.get("data").unwrap_or(Json::null()),
    "format v4 system/message data",
  )
  v4_positive(data.get("turn").unwrap_or(Json::null()), "system/message turn")
  v4_positive(data.get("step").unwrap_or(Json::null()), "system/message step")
  let message = v4_record(
    data.get("message").unwrap_or(Json::null()),
    "format v4 system message",
  )
  let id = v4_text(
    message.get("id").unwrap_or(Json::null()),
    "system message id",
  )
  let _ = id
  if !(message.get("role") is Some(String("system"))) {
    raise Invalid("format v4 system message requires system role")
  }
  let content = match message.get("content") {
    Some(Array(content)) => content
    _ => raise Invalid("format v4 system message requires content array")
  }
  for value in content {
    let block = v4_record(value, "format v4 system content block")
    let block_type = v4_text(
      block.get("type").unwrap_or(Json::null()),
      "system content type",
    )
    match block_type {
      "text" | "reasoning" => {
        let _ = v4_text(
          block.get("text").unwrap_or(Json::null()),
          "system content text",
        )
      }
      "tool-call" => {
        let _ = v4_text(
          block.get("id").unwrap_or(Json::null()),
          "system tool-call id",
        )
        let _ = v4_text(
          block.get("name").unwrap_or(Json::null()),
          "system tool-call name",
        )
        let _ = v4_text(
          block.get("arguments").unwrap_or(Json::null()),
          "system tool-call arguments",
        )
      }
      "image" =>
        assert_v4_system_image_raise(
          block.get("attachment").unwrap_or(Json::null()),
        )
      "tool-result" =>
        raise Invalid(
          "format v4 system content rejects retired tool-result wrappers",
        )
      _ => ()
    }
  }
}

///|
/// Require a non-negative count with a v4 diagnostic.
fn v4_positive(value : Json, subject : String) -> Unit raise SessionFormatError {
  if session_format_count(value, subject) == 0 {
    raise Invalid("format v4 " + subject + " must be positive")
  }
}

///|
/// Require a string, optionally with content.
fn v4_string(
  value : Json,
  subject : String,
  nonempty? : Bool,
) -> Unit raise SessionFormatError {
  let nonempty = match nonempty {
    Some(nonempty) => nonempty
    None => false
  }
  match value {
    String(text) =>
      if nonempty && text.length() == 0 {
        raise Invalid(
          "format v4 " + subject + " requires a string with content",
        )
      }
    _ =>
      raise Invalid(
        "format v4 " +
        subject +
        " requires a string" +
        (if nonempty { " with content" } else { "" }),
      )
  }
}

///|
/// Validate one image attachment reference.
/// Source: `system-message.ts:26` `image`.
fn assert_v4_system_image_raise(value : Json) -> Unit raise SessionFormatError {
  let attachment = v4_record(value, "format v4 system image attachment")
  v4_string(
    attachment.get("attachmentId").unwrap_or(Json::null()),
    "system image attachmentId",
    nonempty=true,
  )
  let media_type = match attachment.get("mediaType") {
    Some(String(media_type)) => media_type
    _ => ""
  }
  if !["image/png", "image/jpeg", "image/webp", "image/gif"].contains(
      media_type,
    ) {
    raise Invalid("format v4 system image requires a supported mediaType")
  }
  let _ = session_format_count(
    attachment.get("bytes").unwrap_or(Json::null()),
    "system image bytes",
  )
  v4_positive(
    attachment.get("width").unwrap_or(Json::null()),
    "system image width",
  )
  v4_positive(
    attachment.get("height").unwrap_or(Json::null()),
    "system image height",
  )
  match attachment.get("name") {
    None => ()
    Some(name) => v4_string(name, "system image name")
  }
  match attachment.get("originalDimensions") {
    None => ()
    Some(value) => {
      let original = v4_record(
        value, "format v4 system image originalDimensions",
      )
      v4_positive(
        original.get("width").unwrap_or(Json::null()),
        "system image original width",
      )
      v4_positive(
        original.get("height").unwrap_or(Json::null()),
        "system image original height",
      )
    }
  }
}

// ---------------------------------------------------------------------------
// Fork results

///|
/// Validate fork-generated not-started results without changing their identity
/// or text.
/// Source: `fork-result.ts:9` `assertV4ForkResult`.
pub fn assert_v4_fork_result(row : Json) -> Result[Unit, SessionFormatError] {
  Ok(assert_v4_fork_result_raise(row)) catch {
    error => Err(error)
  }
}

///|
/// The tail of one string after `start` characters.
fn text_suffix(value : String, start : Int) -> String {
  let buffer = StringBuilder()
  let mut index = start
  while index < value.length() {
    match value.get_char(index) {
      Some(character) => buffer.write_char(character)
      None => ()
    }
    index = index + 1
  }
  buffer.to_string()
}

///|
/// Read canonical decimal digits with no leading zero, or `None` when the
/// value is not one.
fn parse_canonical_decimal(value : String) -> Int? {
  let length = value.length()
  if length == 0 {
    return None
  }
  if length > 1 && value[0] == '0' {
    return None
  }
  let mut result = 0
  let mut index = 0
  while index < length {
    let digit = match value.get_char(index) {
      Some(digit) => digit
      None => return None
    }
    if digit < '0' || digit > '9' {
      return None
    }
    if result > 214748364 {
      return None
    }
    result = result * 10 + (digit.to_int() - 48)
    index = index + 1
  }
  Some(result)
}

///|
/// The raising body of `assert_v4_fork_result`.
fn assert_v4_fork_result_raise(row : Json) -> Unit raise SessionFormatError {
  let fields = match json_object_or_none(row) {
    Some(fields) => fields
    None => return
  }
  if row_type(fields) != "tool/result" {
    return
  }
  let data = match
    json_object_or_none(fields.get("data").unwrap_or(Json::null())) {
    Some(data) => data
    None => return
  }
  let error = match
    json_object_or_none(data.get("error").unwrap_or(Json::null())) {
    Some(error) => error
    None => return
  }
  if !(error.get("code") is Some(String("TOOL_NOT_STARTED"))) {
    return
  }
  let message = match
    json_object_or_none(data.get("message").unwrap_or(Json::null())) {
    Some(message) => message
    None => return
  }
  let message_id = match message.get("id") {
    Some(String(id)) => id
    _ => return
  }
  if !message_id.has_prefix("forked-tool-result-") {
    return
  }
  let source = json_object_or_none(
    message.get("source").unwrap_or(Json::null()),
  )
  let call_id = match source {
    Some(source) =>
      match source.get("callId") {
        Some(String(call_id)) => Some(call_id)
        _ => None
      }
    None => None
  }
  let call_id_text = match call_id {
    Some(call_id) => call_id
    None => ""
  }
  let prefix = "forked-tool-result-" + call_id_text + "-"
  let suffix = text_suffix(message_id, prefix.length())
  let replacing = match fields.get("surfaceOp") {
    Some(Object(operation)) => operation.get("op") is Some(String("replace"))
    _ => false
  }
  let seq = match fields.get("seq") {
    Some(Number(value, ..)) => value
    _ => -1.0
  }
  let sequence = if call_id is Some(_) {
    parse_canonical_decimal(suffix)
  } else {
    None
  }
  let content = match message.get("content") {
    Some(Array(content)) => content
    _ => []
  }
  let text = if content.length() == 1 { Some(content[0]) } else { None }
  let text_is_block = match text {
    Some(block) =>
      match json_object_or_none(block) {
        Some(block) => {
          let type_is_text = block.get("type") is Some(String("text"))
          let text_is_string = block.get("text") is Some(String(_))
          type_is_text && text_is_string
        }
        None => false
      }
    None => false
  }
  let source_event_seqs = fields.get("sourceEventSeqs")
  let replacement_order_ok = match (sequence, seq) {
    (Some(sequence), _) =>
      if replacing {
        seq >= 0.0 && sequence.to_double() < seq
      } else {
        sequence.to_double() == seq
      }
    (None, _) => false
  }
  let metadata_ok = if replacing {
    match source_event_seqs {
      Some(Array(seqs)) => {
        let single = seqs.length() == 1
        let matches_sequence = match (sequence, seqs) {
          (Some(sequence), [Number(value, ..)]) => value.to_int() == sequence
          _ => false
        }
        single && matches_sequence
      }
      _ => false
    }
  } else {
    let is_append = fields.get("surfaceOp") is Some(String("append"))
    source_event_seqs is None && is_append
  }
  let role_ok = message.get("role") is Some(String("tool"))
  let is_error_ok = message.get("isError") is Some(True)
  let tool_call_id_ok = match (message.get("toolCallId"), call_id) {
    (Some(String(tool_call_id)), Some(call_id)) => tool_call_id == call_id
    _ => false
  }
  let source_ok = match source {
    Some(source) => source.get("kind") is Some(String("tool"))
    None => false
  }
  if call_id is None ||
    !message_id.has_prefix(prefix) ||
    sequence is None ||
    !replacement_order_ok ||
    !(error.get("name") is Some(String("ToolNotStartedError"))) ||
    !metadata_ok ||
    !role_ok ||
    !is_error_ok ||
    !tool_call_id_ok ||
    !source_ok ||
    !text_is_block {
    raise Invalid("invalid V4 not-started fork result")
  }
}

// ---------------------------------------------------------------------------
// Tool-role results

///|
/// Validate the native v4 first-class tool-role message of one tool/result row.
/// Source: `tool-role.ts:84` `assertV4ToolResultMessage`.
pub fn assert_v4_tool_result_message(
  event : SessionFormatEvent,
) -> Result[Unit, SessionFormatError] {
  Ok(assert_v4_tool_result_message_raise(event.seq, event.data)) catch {
    error => Err(error)
  }
}

///|
/// The raising body of `assert_v4_tool_result_message`, also used on a raw row.
fn assert_v4_tool_result_message_raise(
  seq : Int,
  data_value : Json,
) -> Unit raise SessionFormatError {
  let subject = "format v4 tool/result at seq " + seq.to_string()
  let data = match json_object_or_none(data_value) {
    Some(data) => data
    None => raise Invalid(subject + " data must be an object")
  }
  let message = match
    json_object_or_none(data.get("message").unwrap_or(Json::null())) {
    Some(message) => message
    None => raise Invalid(subject + " message must be an object")
  }
  let id = match message.get("id") {
    Some(String(id)) => id
    _ => ""
  }
  if id.length() == 0 {
    raise Invalid(subject + " requires a first-class message with a string id")
  }
  if !(message.get("role") is Some(String("tool"))) {
    raise Invalid(subject + " requires a tool-role message")
  }
  let tool_call_id = match message.get("toolCallId") {
    Some(String(tool_call_id)) => Some(tool_call_id)
    _ => None
  }
  let source = json_object_or_none(
    message.get("source").unwrap_or(Json::null()),
  )
  let source_call_id = match source {
    Some(source) =>
      match source.get("callId") {
        Some(String(call_id)) => Some(call_id)
        _ => None
      }
    None => None
  }
  let call_id_ok = match (tool_call_id, source_call_id) {
    (Some(tool_call_id), Some(source_call_id)) =>
      tool_call_id.length() != 0 && tool_call_id == source_call_id
    _ => false
  }
  if !call_id_ok {
    raise Invalid(subject + " requires toolCallId matching its tool source")
  }
  let source_ok = match source {
    Some(source) => source.get("kind") is Some(String("tool"))
    None => false
  }
  if !source_ok {
    raise Invalid(subject + " requires a tool source")
  }
  let content = match message.get("content") {
    Some(Array(content)) => content
    _ => raise Invalid(subject + " requires array content")
  }
  for block in content {
    match json_object_or_none(block) {
      Some(block) =>
        if block.get("type") is Some(String("tool-result")) {
          raise Invalid(
            subject + " content must not contain a released tool-result wrapper",
          )
        }
      None => ()
    }
  }
  match message.get("isError") {
    None => ()
    Some(True) | Some(False) => ()
    Some(_) => raise Invalid(subject + " isError must be boolean when present")
  }
  if data.contains("error") && !(message.get("isError") is Some(True)) {
    raise Invalid(
      subject + " carries error metadata for a non-error tool result",
    )
  }
}

// ---------------------------------------------------------------------------
// Message sources

///|
/// Validate producer attribution in every declared durable message slot.
/// Source: `message-sources.ts:14` `assertV4MessageSources`.
pub fn assert_v4_message_sources(
  event : SessionFormatEvent,
) -> Result[Unit, SessionFormatError] {
  Ok(assert_v4_message_sources_raise(event)) catch {
    error => Err(error)
  }
}

///|
/// The raising body of `assert_v4_message_sources`.
fn assert_v4_message_sources_raise(
  event : SessionFormatEvent,
) -> Unit raise SessionFormatError {
  let _ = map_event_messages_raise(event, v4_source_transform)
}

///|
/// The identity transform that validates one message's producer attribution.
fn v4_source_transform(
  message : Map[String, Json],
) -> Result[Map[String, Json], SessionFormatError] {
  match check_v4_message_source(message) {
    Ok(_) => Ok(message)
    Err(error) => Err(error)
  }
}

///|
/// `assert_v4_message_source_raise` reduced to `Result`, for the message walk.
fn check_v4_message_source(
  message : Map[String, Json],
) -> Result[Unit, SessionFormatError] {
  Ok(assert_v4_message_source_raise(message)) catch {
    error => Err(error)
  }
}

///|
/// Require a producer-owned source kind on one message.
/// Source: `message-sources.ts:7` `source`.
fn assert_v4_message_source_raise(
  message : Map[String, Json],
) -> Unit raise SessionFormatError {
  let source = match
    json_object_or_none(message.get("source").unwrap_or(Json::null())) {
    Some(source) => source
    None =>
      raise Invalid("format v4 message requires a producer-owned source kind")
  }
  match source.get("kind") {
    Some(String(kind)) =>
      if kind.length() == 0 || kind == "plugin" {
        raise Invalid("format v4 message requires a producer-owned source kind")
      }
    _ =>
      raise Invalid("format v4 message requires a producer-owned source kind")
  }
}

///|
/// Refuse retired source syntax after a malformed recoverable row; incomplete
/// messages stay for decoding.
/// Source: `message-sources.ts:24` `assertV4SourceRowAdmission`.
pub fn assert_v4_source_row_admission(
  row : Json,
) -> Result[Unit, SessionFormatError] {
  Ok(assert_v4_source_row_admission_raise(row)) catch {
    error => Err(error)
  }
}

///|
/// The raising body of `assert_v4_source_row_admission`.
fn assert_v4_source_row_admission_raise(
  row : Json,
) -> Unit raise SessionFormatError {
  let fields = match json_object_or_none(row) {
    Some(fields) => fields
    None => return
  }
  let data = match
    json_object_or_none(fields.get("data").unwrap_or(Json::null())) {
    Some(data) => data
    None => return
  }
  let type_name = row_type(fields)
  let messages : Array[Json] = if type_name == "user/message" {
    [Json::object(data)]
  } else if type_name == "system/message" ||
    type_name == "assistant/message" ||
    type_name == "tool/result" {
    [data.get("message").unwrap_or(Json::null())]
  } else if type_name == "agent/inbox/spliced" {
    match data.get("inserted") {
      Some(Array(messages)) => messages
      _ => []
    }
  } else if type_name == "session/title-llm-request" {
    match data.get("messages") {
      Some(Array(messages)) => messages
      _ => []
    }
  } else {
    []
  }
  for message in messages {
    let message = match json_object_or_none(message) {
      Some(message) => message
      None => continue
    }
    match json_object_or_none(message.get("source").unwrap_or(Json::null())) {
      Some(source) =>
        if source.get("kind") is Some(String("plugin")) {
          assert_v4_message_source_raise(message)
        }
      None => ()
    }
  }
}

// ---------------------------------------------------------------------------
// Delivery markers

///|
/// Validate delivery generation and active-generation coordinates before
/// evaluating ownership.
/// Source: `validation.ts:69` `validateDeliveryAccepted`.
pub fn validate_delivery_accepted(
  event : SessionFormatEvent,
  current_version : Int,
) -> Result[String?, SessionFormatError] {
  Ok(validate_delivery_accepted_raise(event, current_version)) catch {
    error => Err(error)
  }
}

///|
/// The raising body of `validate_delivery_accepted`.
fn validate_delivery_accepted_raise(
  event : SessionFormatEvent,
  current_version : Int,
) -> String? raise SessionFormatError {
  if event.type_ != "session-log-deepseek/delivery-accepted" {
    return None
  }
  let data = match json_object_or_none(event.data) {
    Some(data) => data
    None => raise Invalid("delivery-accepted data must be an object")
  }
  let version = session_format_count(
    data.get("sessionFormatVersion").unwrap_or(json_int(0)),
    "delivery sessionFormatVersion",
  )
  if version != current_version {
    return None
  }
  let through_seq = session_format_count(
    data.get("throughSeq").unwrap_or(Json::null()),
    "delivery throughSeq",
  )
  if through_seq >= event.seq {
    raise Invalid("delivery throughSeq must precede its marker")
  }
  match data.get("sessionId") {
    Some(String(id)) =>
      if id.length() == 0 {
        raise Invalid("delivery requires a nonempty Session id")
      } else {
        Some(id)
      }
    _ => raise Invalid("delivery requires a nonempty Session id")
  }
}

// ---------------------------------------------------------------------------
// Row admission

///|
/// Apply native v4 admission before a scanner discards a recoverable suffix.
/// Source: `codec.ts:63` `assertV4RowAdmission`.
pub fn assert_v4_row_admission(
  row : Json,
  known_event_types? : Array[String],
) -> Result[Unit, SessionFormatError] {
  Ok(assert_v4_row_admission_raise(row, known_event_types)) catch {
    error => Err(error)
  }
}

///|
/// The raising body of `assert_v4_row_admission`.
fn assert_v4_row_admission_raise(
  row : Json,
  known_event_types : Array[String]?,
) -> Unit raise SessionFormatError {
  match json_object_or_none(row) {
    Some(fields) => {
      let type_name = row_type(fields)
      let ignorable_developer = type_name == "developer/message" &&
        fields.get("ignorable") is Some(True)
      let vocabulary_knows = match known_event_types {
        Some(types) => types.contains("developer/message")
        None => false
      }
      let deferred = ignorable_developer && !vocabulary_knows
      if deferred {
        // Physical decoding defers an ignorable developer payload to a reader
        // that knows the vocabulary, and admits nothing else on the row.
        return
      }
      assert_v4_developer_data_raise(
        type_name,
        fields.get("data").unwrap_or(Json::null()),
      )
    }
    None => ()
  }
  assert_v4_source_row_admission_raise(row)
  assert_v4_retired_syntax_raise(row)
  assert_v4_system_message_fields_raise(row)
  let fields = match json_object_or_none(row) {
    Some(fields) => fields
    None => return
  }
  if row_type(fields) != "tool/result" {
    return
  }
  assert_v4_tool_result_message_raise(
    row_seq(fields),
    fields.get("data").unwrap_or(Json::null()),
  )
  assert_v4_fork_result_raise(row)
}

// ---------------------------------------------------------------------------
// Artifact restoration

///|
/// Validate v4 inheritance, vocabulary, native message admission, and
/// lifecycle, compaction, tool, retry, title, command, catalog, and delivery
/// ownership.
/// Source: `validation.ts:77` `restoreReleasedV4Artifact`.
pub fn restore_released_v4_artifact(
  artifact : SessionFormatArtifact,
  known_event_types : Array[String],
) -> Result[SessionFormatArtifact, SessionFormatError] {
  Ok(restore_released_v4_artifact_raise(artifact, known_event_types)) catch {
    error => Err(error)
  }
}

///|
/// The raising body of `restore_released_v4_artifact`.
fn restore_released_v4_artifact_raise(
  artifact : SessionFormatArtifact,
  known_event_types : Array[String],
) -> SessionFormatArtifact raise SessionFormatError {
  assert_released_v4_header_raise(artifact.header)
  let cut = artifact.inherited_event_count
  if cut < 0 {
    raise Invalid(
      "format v4 inherited event count must be a non-negative safe integer",
    )
  }
  if cut > artifact.events.length() {
    raise Invalid("format v4 inherited event count exceeds its events")
  }
  if !artifact.header.is_seeded && cut != 0 {
    raise Invalid("unseeded format v4 Session has inherited events")
  }
  let mut last_inherited_marker : Int? = None
  for index, event in artifact.events {
    let known = known_event_types.contains(event.type_)
    if !known && !event.ignorable {
      raise Unsupported(
        "format v4 contains unknown event type " +
        json_quote(event.type_) +
        " at seq " +
        index.to_string(),
      )
    }
    if event.seq != index {
      raise Invalid("format v4 event " + index.to_string() + " is not dense")
    }
    if !known {
      continue
    }
    let row = row_json_of_event(event)
    assert_v4_retired_syntax_raise(row)
    assert_v4_system_message_fields_raise(row)
    if event.type_ == "tool/result" {
      assert_v4_tool_result_message_raise(event.seq, event.data)
    }
    assert_v4_fork_result_raise(row)
    if event.type_ == "session/end-seed" {
      let data = json_object_or_none(event.data)
      match data {
        Some(data) =>
          if data.get("inherited") is Some(True) {
            last_inherited_marker = Some(index)
          }
        None => ()
      }
    }
  }
  if artifact.header.is_seeded && last_inherited_marker != Some(cut) {
    raise Invalid(
      "format v4 seeded header disagrees with its last inherited end-seed marker",
    )
  }
  if !artifact.header.is_seeded && last_inherited_marker is Some(_) {
    raise Invalid(
      "format v4 unseeded Session contains an inherited end-seed marker",
    )
  }
  assert_released_v4_relationships_raise(artifact, known_event_types)
  artifact
}

///|
/// Validate native v4 developer fields, message sources, lifecycle, catalog,
/// and delivery relationships without changing event vocabulary or tail
/// recovery.
/// Source: `validation.ts:107` `assertReleasedV4Relationships`.
pub fn assert_released_v4_relationships(
  artifact : SessionFormatArtifact,
  known_event_types : Array[String],
) -> Result[Unit, SessionFormatError] {
  Ok(assert_released_v4_relationships_raise(artifact, known_event_types)) catch {
    error => Err(error)
  }
}

///|
/// The raising body of `assert_released_v4_relationships`.
fn assert_released_v4_relationships_raise(
  artifact : SessionFormatArtifact,
  known_event_types : Array[String],
) -> Unit raise SessionFormatError {
  let ids : Array[String] = []
  let names : Array[String] = []
  for event in artifact.events {
    if !known_event_types.contains(event.type_) {
      continue
    }
    assert_v4_developer_data_raise(event.type_, event.data)
    assert_v4_message_sources_raise(event)
    let delivery_id = validate_delivery_accepted_raise(event, 4)
    match delivery_id {
      Some(delivery_id) =>
        // The current generation is everything at or after the inherited cut,
        // whether or not `parent_session` is set: an ordinary fork inherits a
        // foreign marker without recording a parent. Source: `validation.ts:118`.
        if event.seq >= artifact.inherited_event_count &&
          delivery_id != artifact.header.id {
          raise Invalid(
            "current-generation delivery marker names the wrong Session",
          )
        }
      None => ()
    }
    if event.type_ == "subagent/catalog" &&
      event.seq >= artifact.inherited_event_count {
      let fact = native_catalog_fact_raise(event.data)
      let id = record_string(fact, "childId")
      if ids.contains(id) {
        raise Invalid("duplicate catalog child " + id)
      }
      ids.push(id)
      // Sibling names are unique by construction, so a log that repeats one
      // makes name lookup ambiguous. Source: `validation.ts:128`.
      match fact.get("name") {
        None => ()
        Some(_) => {
          let name = record_string(fact, "name")
          if names.contains(name) {
            raise Invalid("duplicate catalog child name " + name)
          }
          names.push(name)
        }
      }
    }
  }
  assert_v4_lifecycle_relationships_raise(artifact, known_event_types)
}

///|
/// Validate an own native V4 catalog payload: a historical version, or version
/// 3, which adds the child's name and is written only by native V4 creation.
/// Source: `validation.ts:139` `nativeCatalogFact`.
fn native_catalog_fact_raise(
  value : Json,
) -> Map[String, Json] raise SessionFormatError {
  let fact = match json_object_or_none(value) {
    Some(fact) => fact
    None => return catalog_fact_raise(value, None)
  }
  let version = json_number_or_none(fact.get("version").unwrap_or(Json::null()))
  if version != Some(3.0) {
    return catalog_fact_raise(value, None)
  }
  let child_id_is_string = match fact.get("childId") {
    Some(String(_)) => true
    _ => false
  }
  let mode = match fact.get("mode") {
    Some(String(mode)) => mode
    _ => ""
  }
  let mode_is_native = mode == "continuable" || mode == "external"
  let name_is_valid = match fact.get("name") {
    Some(String(name)) => is_native_catalog_name(name)
    _ => false
  }
  let label_is_string = match fact.get("label") {
    None => true
    Some(String(_)) => true
    Some(_) => false
  }
  let has_string_label = match fact.get("label") {
    Some(String(_)) => true
    _ => false
  }
  if !child_id_is_string ||
    !mode_is_native ||
    !name_is_valid ||
    (mode == "continuable" && !has_string_label) ||
    !label_is_string {
    raise Invalid(
      "subagent/catalog requires a supported versioned catalog fact",
    )
  }
  let _ = session_format_count(
    fact.get("childCreatedAt").unwrap_or(Json::null()),
    "catalog child creation time",
  )
  fact
}

///|
/// Whether a native catalog child name has the durable grammar
/// `^[a-z][a-z0-9-]{0,31}$` and is not the reserved creator name `lead`.
/// Source: `validation.ts:146` the `/^[a-z][a-z0-9-]{0,31}$/u` guard.
fn is_native_catalog_name(name : String) -> Bool {
  if name == "lead" {
    return false
  }
  match name.get_char(0) {
    Some(first) => if first < 'a' || first > 'z' { return false }
    None => return false
  }
  let mut length = 0
  for char in name.iter() {
    length = length + 1
    if length > 32 {
      return false
    }
    if char != '-' &&
      !(char >= 'a' && char <= 'z') &&
      !(char >= '0' && char <= '9') {
      return false
    }
  }
  true
}

// ---------------------------------------------------------------------------
// Testing helper

///|
/// Validate an artifact through the native codec without vocabulary-aware
/// restoration.
/// Source: `testing/validation.ts:8` `assertReleasedV4Artifact`.
pub fn assert_released_v4_artifact(
  artifact : SessionFormatArtifact,
) -> Result[Unit, SessionFormatError] {
  Ok(assert_released_v4_artifact_raise(artifact)) catch {
    error => Err(error)
  }
}

///|
/// The raising body of `assert_released_v4_artifact`.
fn assert_released_v4_artifact_raise(
  artifact : SessionFormatArtifact,
) -> Unit raise SessionFormatError {
  let decoder = create_v4_decoder_raise(
    encode_v4_header_raise(artifact.header, artifact.inherited_event_count),
    Strict,
    None,
  )
  for event in artifact.events {
    let _ = decoder.decode_row_raise(encode_event_raise(event))
  }
  let _ = decoder.finish_raise()
}
