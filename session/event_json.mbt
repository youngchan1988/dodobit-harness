// The v4 event row codec: one durable `SessionEvent` as the JSON object the
// released writer emits.
//
// Source: deepseek-harness `packages/core/session/src/types.ts` (the
// `SessionEventMap` wire shapes) and `packages/session/session-format-*`
// (the envelope spelling). This module is the bridge the stage plan calls for:
// the format packages decode a v4 artifact into logical JSON rows, and
// `event_from_json` turns one row into the typed `SessionEvent` a
// `Session::from_restore` seed needs. `event_to_json` is its inverse, so a
// decoded row re-encodes field-for-field.
//
// Deviations from the TS source, all deliberate:
// - TS has no such module: its `SessionEvent` IS the JSON object, and the
//   persistence layer stringifies it directly. The port's event payloads are
//   closed structs, so the conversion has to be written out.
// - Unknown event types become `Extension(type, data)` — the same escape the
//   persistence read path already uses — and only when the type is in the
//   session vocabulary or the row carries `ignorable: true`. A required
//   unknown type is refused, matching `restore_released_v4_artifact`.
// - `ReplayEnvelope`'s two halves are JSON text in the port (`llm/types.mbt`).
//   They are parsed back into JSON values on the way out and stringified on
//   the way in, so an adapter's opaque replay state survives the round trip
//   without the codec interpreting it.
// - `surfaceOp` accepts only the current spelling the released encoder writes:
//   `"append"` or `{ op: "replace", startSeq, endSeq }`. The v2 `start`/`end`
//   spelling is a migration input owned by `session_format`, not this codec.
// - `sourceEventSeqs` is decoded and encoded through `seq_ranges.mbt`, the
//   same scalar-or-pair run compression the physical writer uses, so the
//   round trip is byte-equivalent rather than merely value-equivalent.

///|
/// The failure of one row decode. Private: every public entry point reports it
/// as the message `event_from_json` returns.
priv suberror EventJsonError {
  EventJsonError(String)
}

///|
/// Decode one v4 event row into a `SessionEvent`.
///
/// `value` is one logical row: `type`, `seq`, `time`, `data`, and the optional
/// envelope members. The result is the typed event `Session::from_restore`
/// accepts.
pub fn event_from_json(value : Json) -> Result[SessionEvent, String] {
  Ok(event_from_json_raise(value)) catch {
    EventJsonError(message) => Err(message)
  }
}

///|
/// The raising body of `event_from_json`.
fn event_from_json_raise(value : Json) -> SessionEvent raise EventJsonError {
  let fields = ej_object(value, "event")
  let type_name = ej_string(
    fields.get("type").unwrap_or(Json::null()),
    "event type",
  )
  if type_name.length() == 0 {
    raise EventJsonError("event type must be a nonempty string")
  }
  let seq_value = ej_count(
    fields.get("seq").unwrap_or(Json::null()),
    "event seq",
  )
  let time = ej_time(fields.get("time").unwrap_or(Json::null()))
  let data = fields.get("data").unwrap_or(Json::null())
  let ignorable = match fields.get("ignorable") {
    None => false
    Some(True) => true
    Some(_) => raise EventJsonError("event ignorable must be true when present")
  }
  let surface_op = ej_surface_op(fields)
  let source_event_seqs = ej_source_event_seqs(fields, seq_value)
  let data_value = event_data_from_json(type_name, data, ignorable)
  {
    seq: ej_session_seq(seq_value),
    time,
    data: data_value,
    ignorable,
    surface_op,
    source_event_seqs,
  }
}

///|
/// Decode one payload by event type.
fn event_data_from_json(
  type_name : String,
  data : Json,
  ignorable : Bool,
) -> SessionEventData raise EventJsonError {
  match type_name {
    "turn/start" =>
      TurnStart({ turn: ej_count(ej_field(data, "turn", type_name), "turn"), })
    "turn/end" =>
      TurnEnd({
        turn: ej_count(ej_field(data, "turn", type_name), "turn"),
        reason: ej_turn_end_reason(ej_field(data, "reason", type_name)),
      })
    "step/start" =>
      StepStart({
        turn: ej_count(ej_field(data, "turn", type_name), "turn"),
        step: ej_count(ej_field(data, "step", type_name), "step"),
      })
    "step/end" =>
      StepEnd({
        turn: ej_count(ej_field(data, "turn", type_name), "turn"),
        step: ej_count(ej_field(data, "step", type_name), "step"),
      })
    "user/message" =>
      UserMessage(
        match @llm.message_from_json(data) {
          Some(message) => message
          None => raise EventJsonError("user/message requires a message")
        },
      )
    "system/message" =>
      SystemMessage({
        turn: ej_count(ej_field(data, "turn", type_name), "turn"),
        step: ej_count(ej_field(data, "step", type_name), "step"),
        message: ej_message(ej_field(data, "message", type_name)),
      })
    "developer/message" => {
      let fields = ej_object(data, "developer/message data")
      DeveloperMessage({
        turn: ej_count(ej_field(data, "turn", type_name), "turn"),
        step: ej_count(ej_field(data, "step", type_name), "step"),
        message: ej_message(ej_field(data, "message", type_name)),
        header_seq: match fields.get("headerSeq") {
          None => None
          Some(value) => Some(ej_session_seq(ej_count(value, "headerSeq")))
        },
      })
    }
    "assistant/message" => {
      let fields = ej_object(data, "assistant/message data")
      AssistantMessage({
        turn: ej_count(ej_field(data, "turn", type_name), "turn"),
        step: ej_count(ej_field(data, "step", type_name), "step"),
        message: ej_message(ej_field(data, "message", type_name)),
        stream: ej_stream(
          ej_field(data, "stream", type_name),
          "assistant/message stream",
        ),
        usage: match fields.get("usage") {
          None => None
          Some(value) => Some(ej_token_usage(value))
        },
        interrupted: fields.get("interrupted") is Some(True),
      })
    }
    "assistant/attempt" =>
      AssistantAttempt({
        turn: ej_count(ej_field(data, "turn", type_name), "turn"),
        step: ej_count(ej_field(data, "step", type_name), "step"),
        stream: ej_stream(
          ej_field(data, "stream", type_name),
          "assistant/attempt stream",
        ),
      })
    "tool/call" =>
      ToolCall({
        turn: ej_count(ej_field(data, "turn", type_name), "turn"),
        step: ej_count(ej_field(data, "step", type_name), "step"),
        call_id: @llm.tool_call_id(
          ej_string(ej_field(data, "callId", type_name), "tool/call callId"),
        ),
        name: ej_string(ej_field(data, "name", type_name), "tool/call name"),
        arguments: ej_string(
          ej_field(data, "arguments", type_name),
          "tool/call arguments",
        ),
      })
    "tool/result" => {
      let fields = ej_object(data, "tool/result data")
      ToolResult({
        turn: ej_count(ej_field(data, "turn", type_name), "turn"),
        step: ej_count(ej_field(data, "step", type_name), "step"),
        message: ej_message(ej_field(data, "message", type_name)),
        error: match fields.get("error") {
          None => None
          Some(value) => Some(ej_tool_error(value))
        },
        meta: fields.get("meta"),
      })
    }
    "request/header" => {
      let fields = ej_object(data, "request/header data")
      RequestHeader({
        header: ej_epoch_header(ej_field(data, "header", type_name)),
        reason: ej_request_header_reason(ej_field(data, "reason", type_name)),
        starts_series: fields.get("startsSeries") is Some(True),
      })
    }
    "request/context" => RequestContextRecord(ej_request_context(data))
    "session/end-seed" => {
      let fields = ej_object(data, "session/end-seed data")
      SessionEndSeed({ inherited: fields.get("inherited") is Some(True), })
    }
    "agent/inbox/spliced" => {
      let fields = ej_object(data, "agent/inbox/spliced data")
      AgentInboxSpliced({
        target: ej_inbox_target(ej_field(data, "target", type_name)),
        start: ej_count(ej_field(data, "start", type_name), "splice start"),
        removed_count: match fields.get("removedCount") {
          None => None
          Some(value) => Some(ej_count(value, "splice removedCount"))
        },
        inserted: ej_messages(
          ej_field(data, "inserted", type_name),
          "splice inserted",
        ),
        canceled: fields.get("canceled") is Some(True) ||
        fields.get("outcome") is Some(String("canceled")),
      })
    }
    _ =>
      if is_known_session_event_type(type_name) || ignorable {
        Extension(type_name, data)
      } else {
        raise EventJsonError(
          "unknown required event type " + ej_quote(type_name),
        )
      }
  }
}

///|
/// Encode one `SessionEvent` as its v4 row.
pub fn event_to_json(event : SessionEvent) -> Json {
  let fields : Map[String, Json] = Map([])
  fields["type"] = Json::string(event.event_type())
  fields["seq"] = Json::number(event.seq.value.to_double())
  fields["time"] = Json::number(event.time.to_double())
  fields["data"] = event_data_to_json(event.data)
  if event.ignorable {
    fields["ignorable"] = Json::boolean(true)
  }
  match event.surface_op {
    Some(Append) => fields["surfaceOp"] = Json::string("append")
    Some(Replace(start_seq, end_seq)) =>
      fields["surfaceOp"] = Json::object({
        "op": Json::string("replace"),
        "startSeq": Json::number(start_seq.value.to_double()),
        "endSeq": Json::number(end_seq.value.to_double()),
      })
    None => ()
  }
  match event.source_event_seqs {
    Some(seqs) => fields["sourceEventSeqs"] = ej_encode_source_events(seqs)
    None => ()
  }
  Json::object(fields)
}

///|
/// Encode one event payload by variant.
fn event_data_to_json(data : SessionEventData) -> Json {
  match data {
    TurnStart(payload) => Json::object({ "turn": ej_int(payload.turn) })
    TurnEnd(payload) =>
      Json::object({
        "turn": ej_int(payload.turn),
        "reason": ej_turn_end_reason_to_json(payload.reason),
      })
    StepStart(payload) =>
      Json::object({
        "turn": ej_int(payload.turn),
        "step": ej_int(payload.step),
      })
    StepEnd(payload) =>
      Json::object({
        "turn": ej_int(payload.turn),
        "step": ej_int(payload.step),
      })
    UserMessage(message) => @llm.message_to_json(message)
    SystemMessage(payload) =>
      Json::object({
        "turn": ej_int(payload.turn),
        "step": ej_int(payload.step),
        "message": @llm.message_to_json(payload.message),
      })
    DeveloperMessage(payload) => {
      let fields : Map[String, Json] = {
        "turn": ej_int(payload.turn),
        "step": ej_int(payload.step),
        "message": @llm.message_to_json(payload.message),
      }
      match payload.header_seq {
        Some(seq) => fields["headerSeq"] = ej_int(seq.value)
        None => ()
      }
      Json::object(fields)
    }
    AssistantMessage(payload) => {
      let fields : Map[String, Json] = {
        "turn": ej_int(payload.turn),
        "step": ej_int(payload.step),
        "message": @llm.message_to_json(payload.message),
        "stream": ej_stream_to_json(payload.stream),
      }
      match payload.usage {
        Some(usage) => fields["usage"] = ej_token_usage_to_json(usage)
        None => ()
      }
      if payload.interrupted {
        fields["interrupted"] = Json::boolean(true)
      }
      Json::object(fields)
    }
    AssistantAttempt(payload) =>
      Json::object({
        "turn": ej_int(payload.turn),
        "step": ej_int(payload.step),
        "stream": ej_stream_to_json(payload.stream),
      })
    ToolCall(payload) =>
      Json::object({
        "turn": ej_int(payload.turn),
        "step": ej_int(payload.step),
        "callId": Json::string(payload.call_id.value),
        "name": Json::string(payload.name),
        "arguments": Json::string(payload.arguments),
      })
    ToolResult(payload) => {
      let fields : Map[String, Json] = {
        "turn": ej_int(payload.turn),
        "step": ej_int(payload.step),
        "message": @llm.message_to_json(payload.message),
      }
      match payload.error {
        Some(error) => fields["error"] = ej_tool_error_to_json(error)
        None => ()
      }
      match payload.meta {
        Some(meta) => fields["meta"] = meta
        None => ()
      }
      Json::object(fields)
    }
    RequestHeader(payload) => {
      let fields : Map[String, Json] = {
        "header": ej_epoch_header_to_json(payload.header),
        "reason": Json::string(ej_request_header_reason_name(payload.reason)),
      }
      if payload.starts_series {
        fields["startsSeries"] = Json::boolean(true)
      }
      Json::object(fields)
    }
    RequestContextRecord(payload) => ej_request_context_to_json(payload)
    SessionEndSeed(payload) =>
      if payload.inherited {
        Json::object({ "inherited": Json::boolean(true) })
      } else {
        Json::object({})
      }
    AgentInboxSpliced(payload) => {
      let fields : Map[String, Json] = {
        "target": Json::string(payload.target.label()),
        "start": ej_int(payload.start),
        "inserted": @llm.messages_to_json(payload.inserted),
      }
      match payload.removed_count {
        Some(count) => fields["removedCount"] = ej_int(count)
        None => ()
      }
      if payload.canceled {
        fields["outcome"] = Json::string("canceled")
      }
      Json::object(fields)
    }
    Extension(_, data) =>
      // The extension type name is the row's `type`; the payload is the data.
      data
  }
}

// ---------------------------------------------------------------------------
// JSON readers

///|
/// Require a JSON object.
fn ej_object(
  value : Json,
  subject : String,
) -> Map[String, Json] raise EventJsonError {
  match value {
    Object(fields) => fields
    _ => raise EventJsonError(subject + " must be an object")
  }
}

///|
/// Require a JSON string.
fn ej_string(value : Json, subject : String) -> String raise EventJsonError {
  match value {
    String(text) => text
    _ => raise EventJsonError(subject + " must be a string")
  }
}

///|
/// Require one member of a payload object.
fn ej_field(
  data : Json,
  key : String,
  type_name : String,
) -> Json raise EventJsonError {
  let fields = ej_object(data, type_name + " data")
  match fields.get(key) {
    Some(value) => value
    None => raise EventJsonError(type_name + " data lacks " + key)
  }
}

///|
/// Require a non-negative integer.
fn ej_count(value : Json, subject : String) -> Int raise EventJsonError {
  match value {
    Number(number, ..) => {
      if number.is_nan() ||
        number.is_inf() ||
        number < 0.0 ||
        number > 2147483647.0 {
        raise EventJsonError(subject + " must be a non-negative integer")
      }
      let count = number.to_int()
      if count.to_double() != number {
        raise EventJsonError(subject + " must be a non-negative integer")
      }
      count
    }
    _ => raise EventJsonError(subject + " must be a non-negative integer")
  }
}

///|
/// Require a millisecond timestamp.
fn ej_time(value : Json) -> Int64 raise EventJsonError {
  match value {
    Number(number, ..) => {
      if number.is_nan() || number.is_inf() {
        raise EventJsonError("event time must be a safe integer")
      }
      let time = number.to_int64()
      if time.to_double() != number {
        raise EventJsonError("event time must be a safe integer")
      }
      time
    }
    _ => raise EventJsonError("event time must be a safe integer")
  }
}

///|
/// Encode one non-negative integer.
fn ej_int(value : Int) -> Json {
  Json::number(value.to_double())
}

///|
/// Require a session sequence number.
fn ej_session_seq(value : Int) -> SessionSeq raise EventJsonError {
  match session_seq(value) {
    Ok(seq) => seq
    Err(message) => raise EventJsonError(message)
  }
}

///|
/// Quote one string as JSON text for a diagnostic.
fn ej_quote(value : String) -> String {
  Json::string(value).stringify()
}

///|
/// Require one message.
fn ej_message(value : Json) -> @llm.Message raise EventJsonError {
  match @llm.message_from_json(value) {
    Some(message) => message
    None => raise EventJsonError("event requires a readable message")
  }
}

///|
/// Require a message array.
fn ej_messages(
  value : Json,
  subject : String,
) -> Array[@llm.Message] raise EventJsonError {
  let values = match value {
    Array(values) => values
    _ => raise EventJsonError(subject + " must be an array")
  }
  match @llm.messages_from_json(values) {
    Some(messages) => messages
    None => raise EventJsonError(subject + " must contain readable messages")
  }
}

///|
/// Decode the envelope's surface transition.
fn ej_surface_op(fields : Map[String, Json]) -> SurfaceOp? raise EventJsonError {
  match fields.get("surfaceOp") {
    None => None
    Some(String("append")) => Some(Append)
    Some(Object(operation)) => {
      let start = ej_count(
        operation.get("startSeq").unwrap_or(Json::null()),
        "surfaceOp startSeq",
      )
      let end = ej_count(
        operation.get("endSeq").unwrap_or(Json::null()),
        "surfaceOp endSeq",
      )
      Some(Replace(ej_session_seq(start), ej_session_seq(end)))
    }
    Some(_) => raise EventJsonError("surfaceOp must be append or a replacement")
  }
}

///|
/// Decode the envelope's source events, expanding stored ranges.
fn ej_source_event_seqs(
  fields : Map[String, Json],
  event_seq : Int,
) -> Array[SessionSeq]? raise EventJsonError {
  let entries = match fields.get("sourceEventSeqs") {
    None => return None
    Some(Array(entries)) => entries
    Some(_) => raise EventJsonError("sourceEventSeqs must be an array")
  }
  let encoded : Array[EncodedSeq] = []
  for entry in entries {
    match entry {
      Array(pair) =>
        if pair.length() != 2 {
          raise EventJsonError(
            "sourceEventSeqs range must be a [start, end] pair",
          )
        } else {
          encoded.push(
            Range(
              ej_count(pair[0], "sourceEventSeqs range start"),
              ej_count(pair[1], "sourceEventSeqs range end"),
            ),
          )
        }
      _ => encoded.push(Single(ej_count(entry, "sourceEventSeqs member")))
    }
  }
  let decoded = match decode_seq_ranges(encoded, max_entries=event_seq) {
    Ok(decoded) => decoded
    Err(message) => raise EventJsonError(message)
  }
  let seqs : Array[SessionSeq] = []
  for value in decoded {
    seqs.push(ej_session_seq(value))
  }
  Some(seqs)
}

///|
/// Encode source events with the shared scalar-or-pair run compression.
fn ej_encode_source_events(seqs : Array[SessionSeq]) -> Json {
  let values : Array[Int] = []
  for seq in seqs {
    values.push(seq.value)
  }
  let encoded : Array[Json] = []
  for entry in encode_seq_ranges(values) {
    match entry {
      Single(value) => encoded.push(ej_int(value))
      Range(start, end) =>
        encoded.push(Json::array([ej_int(start), ej_int(end)]))
    }
  }
  Json::array(encoded)
}

// ---------------------------------------------------------------------------
// Turn end

///|
/// Decode one turn-end reason.
fn ej_turn_end_reason(value : Json) -> TurnEndReason raise EventJsonError {
  let fields = ej_object(value, "turn/end reason")
  let kind = ej_string(
    fields.get("kind").unwrap_or(Json::null()),
    "turn/end reason kind",
  )
  match kind {
    "completed" => Completed
    "blocked" => Blocked
    "max-tokens" => MaxTokens
    "interrupted" => Interrupted
    "forked" => Forked
    "aborted" =>
      Aborted(
        ej_turn_end_cancel_cause(fields.get("reason").unwrap_or(Json::null())),
      )
    "error" =>
      Error(ej_llm_failure(fields.get("error").unwrap_or(Json::null())))
    _ => raise EventJsonError("turn/end reason kind is not supported")
  }
}

///|
/// Encode one turn-end reason.
fn ej_turn_end_reason_to_json(reason : TurnEndReason) -> Json {
  match reason {
    Completed => Json::object({ "kind": Json::string("completed") })
    Blocked => Json::object({ "kind": Json::string("blocked") })
    MaxTokens => Json::object({ "kind": Json::string("max-tokens") })
    Interrupted => Json::object({ "kind": Json::string("interrupted") })
    Forked => Json::object({ "kind": Json::string("forked") })
    Aborted(cause) =>
      Json::object({
        "kind": Json::string("aborted"),
        "reason": ej_turn_end_cancel_cause_to_json(cause),
      })
    Error(failure) =>
      Json::object({
        "kind": Json::string("error"),
        "error": ej_llm_failure_to_json(failure),
      })
  }
}

///|
/// Decode one durable cancellation cause.
fn ej_turn_end_cancel_cause(
  value : Json,
) -> TurnEndCancelCause raise EventJsonError {
  let fields = ej_object(value, "cancel cause")
  let kind = ej_string(
    fields.get("kind").unwrap_or(Json::null()),
    "cancel cause kind",
  )
  match kind {
    "legacy" => Legacy
    "user" => Cause(User)
    "parent" => Cause(Parent)
    "disposed" => Cause(Disposed)
    "hook" =>
      Cause(
        Hook(
          ej_string(
            fields.get("reason").unwrap_or(Json::null()),
            "cancel cause reason",
          ),
        ),
      )
    _ => raise EventJsonError("cancel cause kind is not supported")
  }
}

///|
/// Encode one durable cancellation cause.
fn ej_turn_end_cancel_cause_to_json(cause : TurnEndCancelCause) -> Json {
  match cause {
    Legacy => Json::object({ "kind": Json::string("legacy") })
    Cause(User) => Json::object({ "kind": Json::string("user") })
    Cause(Parent) => Json::object({ "kind": Json::string("parent") })
    Cause(Disposed) => Json::object({ "kind": Json::string("disposed") })
    Cause(Hook(reason)) =>
      Json::object({
        "kind": Json::string("hook"),
        "reason": Json::string(reason),
      })
  }
}

// ---------------------------------------------------------------------------
// Provider facts

///|
/// Decode one serializable provider failure.
fn ej_llm_failure(value : Json) -> @llm.LlmFailure raise EventJsonError {
  let fields = ej_object(value, "llm failure")
  {
    message: ej_string(
      fields.get("message").unwrap_or(Json::null()),
      "llm failure message",
    ),
    code: ej_string(
      fields.get("code").unwrap_or(Json::null()),
      "llm failure code",
    ),
    status: ej_opt_count(fields, "status"),
    provider_retry_after_ms: ej_opt_count(fields, "providerRetryAfterMs"),
    request_id: ej_opt_string(fields, "requestId"),
    offload_images: ej_opt_count(fields, "offloadImages"),
  }
}

///|
/// Encode one serializable provider failure.
fn ej_llm_failure_to_json(failure : @llm.LlmFailure) -> Json {
  let fields : Map[String, Json] = {
    "message": Json::string(failure.message),
    "code": Json::string(failure.code),
  }
  ej_put_opt_int(fields, "status", failure.status)
  ej_put_opt_int(
    fields,
    "providerRetryAfterMs",
    failure.provider_retry_after_ms,
  )
  match failure.request_id {
    Some(request_id) => fields["requestId"] = Json::string(request_id)
    None => ()
  }
  ej_put_opt_int(fields, "offloadImages", failure.offload_images)
  Json::object(fields)
}

///|
/// Read one optional non-negative integer member.
fn ej_opt_count(
  fields : Map[String, Json],
  key : String,
) -> Int? raise EventJsonError {
  match fields.get(key) {
    None => None
    Some(value) => Some(ej_count(value, key))
  }
}

///|
/// Read one optional string member.
fn ej_opt_string(
  fields : Map[String, Json],
  key : String,
) -> String? raise EventJsonError {
  match fields.get(key) {
    None => None
    Some(value) => Some(ej_string(value, key))
  }
}

///|
/// Write one optional integer member.
fn ej_put_opt_int(
  fields : Map[String, Json],
  key : String,
  value : Int?,
) -> Unit {
  match value {
    Some(value) => fields[key] = ej_int(value)
    None => ()
  }
}

///|
/// Decode one token-accounting record.
fn ej_token_usage(value : Json) -> @llm.TokenUsage raise EventJsonError {
  let fields = ej_object(value, "token usage")
  {
    input_tokens: ej_count(
      fields.get("inputTokens").unwrap_or(Json::null()),
      "token usage inputTokens",
    ),
    output_tokens: ej_count(
      fields.get("outputTokens").unwrap_or(Json::null()),
      "token usage outputTokens",
    ),
    total_tokens: ej_opt_count(fields, "totalTokens"),
    cache_read_tokens: ej_opt_count(fields, "cacheReadTokens"),
    cache_write_tokens: ej_opt_count(fields, "cacheWriteTokens"),
    reasoning_tokens: ej_opt_count(fields, "reasoningTokens"),
  }
}

///|
/// Encode one token-accounting record.
fn ej_token_usage_to_json(usage : @llm.TokenUsage) -> Json {
  let fields : Map[String, Json] = {
    "inputTokens": ej_int(usage.input_tokens),
    "outputTokens": ej_int(usage.output_tokens),
  }
  ej_put_opt_int(fields, "totalTokens", usage.total_tokens)
  ej_put_opt_int(fields, "cacheReadTokens", usage.cache_read_tokens)
  ej_put_opt_int(fields, "cacheWriteTokens", usage.cache_write_tokens)
  ej_put_opt_int(fields, "reasoningTokens", usage.reasoning_tokens)
  Json::object(fields)
}

///|
/// Decode one tool failure identity.
fn ej_tool_error(value : Json) -> ToolErrorInfo raise EventJsonError {
  let fields = ej_object(value, "tool result error")
  {
    name: ej_string(
      fields.get("name").unwrap_or(Json::null()),
      "tool result error name",
    ),
    code: ej_string(
      fields.get("code").unwrap_or(Json::null()),
      "tool result error code",
    ),
    reason: ej_opt_string(fields, "reason"),
  }
}

///|
/// Encode one tool failure identity.
fn ej_tool_error_to_json(error : ToolErrorInfo) -> Json {
  let fields : Map[String, Json] = {
    "name": Json::string(error.name),
    "code": Json::string(error.code),
  }
  match error.reason {
    Some(reason) => fields["reason"] = Json::string(reason)
    None => ()
  }
  Json::object(fields)
}

// ---------------------------------------------------------------------------
// Stream records

///|
/// Decode one attempt stream.
fn ej_stream(
  value : Json,
  subject : String,
) -> Array[@llm.AssistantStreamRecord] raise EventJsonError {
  let entries = match value {
    Array(entries) => entries
    _ => raise EventJsonError(subject + " must be an array")
  }
  let records : Array[@llm.AssistantStreamRecord] = []
  for entry in entries {
    records.push(ej_stream_record(entry, subject))
  }
  records
}

///|
/// Encode one attempt stream.
fn ej_stream_to_json(records : Array[@llm.AssistantStreamRecord]) -> Json {
  let encoded : Array[Json] = []
  for record in records {
    encoded.push(ej_stream_record_to_json(record))
  }
  Json::array(encoded)
}

///|
/// Decode one compact stream record.
fn ej_stream_record(
  value : Json,
  subject : String,
) -> @llm.AssistantStreamRecord raise EventJsonError {
  let fields = ej_object(value, subject + " record")
  let type_name = ej_string(
    fields.get("type").unwrap_or(Json::null()),
    subject + " record type",
  )
  match type_name {
    "text-chunks" =>
      Run(
        TextRun(
          ej_time(fields.get("time0").unwrap_or(Json::null())),
          ej_count(
            fields.get("index").unwrap_or(Json::null()),
            subject + " record index",
          ),
          ej_times(fields.get("dt").unwrap_or(Json::null()), subject),
          ej_texts(fields.get("texts").unwrap_or(Json::null()), subject),
        ),
      )
    "reasoning-chunks" =>
      Run(
        ReasoningRun(
          ej_time(fields.get("time0").unwrap_or(Json::null())),
          ej_count(
            fields.get("index").unwrap_or(Json::null()),
            subject + " record index",
          ),
          ej_times(fields.get("dt").unwrap_or(Json::null()), subject),
          ej_texts(fields.get("texts").unwrap_or(Json::null()), subject),
        ),
      )
    "tool-call-chunks" =>
      Run(
        ToolCallRun(
          ej_time(fields.get("time0").unwrap_or(Json::null())),
          ej_count(
            fields.get("index").unwrap_or(Json::null()),
            subject + " record index",
          ),
          ej_times(fields.get("dt").unwrap_or(Json::null()), subject),
          @llm.tool_call_id(
            ej_string(
              fields.get("id").unwrap_or(Json::null()),
              subject + " record id",
            ),
          ),
          ej_opt_string(fields, "name"),
          ej_texts(fields.get("args").unwrap_or(Json::null()), subject),
        ),
      )
    "chunk" =>
      Chunk(
        ej_time(fields.get("time").unwrap_or(Json::null())),
        ej_stream_chunk(fields.get("chunk").unwrap_or(Json::null()), subject),
      )
    _ => raise EventJsonError(subject + " record type is not supported")
  }
}

///|
/// Encode one compact stream record.
fn ej_stream_record_to_json(record : @llm.AssistantStreamRecord) -> Json {
  match record {
    Run(TextRun(time0, index, dts, texts)) =>
      Json::object({
        "type": Json::string("text-chunks"),
        "time0": Json::number(time0.to_double()),
        "index": ej_int(index),
        "dt": ej_times_to_json(dts),
        "texts": ej_texts_to_json(texts),
      })
    Run(ReasoningRun(time0, index, dts, texts)) =>
      Json::object({
        "type": Json::string("reasoning-chunks"),
        "time0": Json::number(time0.to_double()),
        "index": ej_int(index),
        "dt": ej_times_to_json(dts),
        "texts": ej_texts_to_json(texts),
      })
    Run(ToolCallRun(time0, index, dts, id, name, args)) => {
      let fields : Map[String, Json] = {
        "type": Json::string("tool-call-chunks"),
        "time0": Json::number(time0.to_double()),
        "index": ej_int(index),
        "dt": ej_times_to_json(dts),
        "id": Json::string(id.value),
        "args": ej_texts_to_json(args),
      }
      match name {
        Some(name) => fields["name"] = Json::string(name)
        None => ()
      }
      Json::object(fields)
    }
    Chunk(time, chunk) =>
      Json::object({
        "type": Json::string("chunk"),
        "time": Json::number(time.to_double()),
        "chunk": ej_stream_chunk_to_json(chunk),
      })
  }
}

///|
/// Decode one delta-gap list.
fn ej_times(
  value : Json,
  subject : String,
) -> Array[Int64] raise EventJsonError {
  let entries = match value {
    Array(entries) => entries
    _ => raise EventJsonError(subject + " record dt must be an array")
  }
  let times : Array[Int64] = []
  for entry in entries {
    match entry {
      Number(number, ..) => {
        if number.is_nan() || number.is_inf() {
          raise EventJsonError(subject + " record dt must be integers")
        }
        let time = number.to_int64()
        if time.to_double() != number {
          raise EventJsonError(subject + " record dt must be integers")
        }
        times.push(time)
      }
      _ => raise EventJsonError(subject + " record dt must be integers")
    }
  }
  times
}

///|
/// Encode one delta-gap list.
fn ej_times_to_json(times : Array[Int64]) -> Json {
  let encoded : Array[Json] = []
  for time in times {
    encoded.push(Json::number(time.to_double()))
  }
  Json::array(encoded)
}

///|
/// Decode one fragment list.
fn ej_texts(
  value : Json,
  subject : String,
) -> Array[String] raise EventJsonError {
  let entries = match value {
    Array(entries) => entries
    _ => raise EventJsonError(subject + " record fragments must be an array")
  }
  let texts : Array[String] = []
  for entry in entries {
    texts.push(ej_string(entry, subject + " record fragment"))
  }
  texts
}

///|
/// Encode one fragment list.
fn ej_texts_to_json(texts : Array[String]) -> Json {
  let encoded : Array[Json] = []
  for text in texts {
    encoded.push(Json::string(text))
  }
  Json::array(encoded)
}

///|
/// Decode one raw stream chunk.
fn ej_stream_chunk(
  value : Json,
  subject : String,
) -> @llm.StreamChunk raise EventJsonError {
  let fields = ej_object(value, subject + " chunk")
  let type_name = ej_string(
    fields.get("type").unwrap_or(Json::null()),
    subject + " chunk type",
  )
  match type_name {
    "block-start" =>
      BlockStart(
        ej_count(
          fields.get("index").unwrap_or(Json::null()),
          "block-start index",
        ),
        ej_block_type(
          ej_string(
            fields.get("blockType").unwrap_or(Json::null()),
            "block-start blockType",
          ),
        ),
      )
    "text-delta" =>
      TextDelta(
        ej_count(
          fields.get("index").unwrap_or(Json::null()),
          "text-delta index",
        ),
        ej_string(fields.get("text").unwrap_or(Json::null()), "text-delta text"),
      )
    "reasoning-delta" =>
      ReasoningDelta(
        ej_count(
          fields.get("index").unwrap_or(Json::null()),
          "reasoning-delta index",
        ),
        ej_string(
          fields.get("text").unwrap_or(Json::null()),
          "reasoning-delta text",
        ),
      )
    "tool-call-delta" =>
      ToolCallDelta(
        ej_count(
          fields.get("index").unwrap_or(Json::null()),
          "tool-call-delta index",
        ),
        @llm.tool_call_id(
          ej_string(
            fields.get("id").unwrap_or(Json::null()),
            "tool-call-delta id",
          ),
        ),
        ej_opt_string(fields, "name"),
        ej_string(
          fields.get("argumentsDelta").unwrap_or(Json::null()),
          "tool-call-delta argumentsDelta",
        ),
      )
    "block-end" =>
      BlockEnd(
        ej_count(fields.get("index").unwrap_or(Json::null()), "block-end index"),
        ej_content_block(fields.get("block").unwrap_or(Json::null())),
      )
    "usage" =>
      Usage(ej_token_usage(fields.get("usage").unwrap_or(Json::null())))
    "finish" =>
      Finish(
        ej_finish_reason(fields.get("reason").unwrap_or(Json::null())),
        match fields.get("replayState") {
          None => None
          Some(value) => Some(ej_replay_envelope(value))
        },
      )
    _ => raise EventJsonError(subject + " chunk type is not supported")
  }
}

///|
/// Encode one raw stream chunk.
fn ej_stream_chunk_to_json(chunk : @llm.StreamChunk) -> Json {
  match chunk {
    BlockStart(index, block_type) =>
      Json::object({
        "type": Json::string("block-start"),
        "index": ej_int(index),
        "blockType": Json::string(ej_block_type_name(block_type)),
      })
    TextDelta(index, text) =>
      Json::object({
        "type": Json::string("text-delta"),
        "index": ej_int(index),
        "text": Json::string(text),
      })
    ReasoningDelta(index, text) =>
      Json::object({
        "type": Json::string("reasoning-delta"),
        "index": ej_int(index),
        "text": Json::string(text),
      })
    ToolCallDelta(index, id, name, arguments_delta) => {
      let fields : Map[String, Json] = {
        "type": Json::string("tool-call-delta"),
        "index": ej_int(index),
        "id": Json::string(id.value),
        "argumentsDelta": Json::string(arguments_delta),
      }
      match name {
        Some(name) => fields["name"] = Json::string(name)
        None => ()
      }
      Json::object(fields)
    }
    BlockEnd(index, block) =>
      Json::object({
        "type": Json::string("block-end"),
        "index": ej_int(index),
        "block": @llm.content_block_to_json(block),
      })
    Usage(usage) =>
      Json::object({
        "type": Json::string("usage"),
        "usage": ej_token_usage_to_json(usage),
      })
    Finish(reason, replay) => {
      let fields : Map[String, Json] = {
        "type": Json::string("finish"),
        "reason": ej_finish_reason_to_json(reason),
      }
      match replay {
        Some(envelope) =>
          fields["replayState"] = ej_replay_envelope_to_json(envelope)
        None => ()
      }
      Json::object(fields)
    }
  }
}

///|
/// Decode one block kind tag.
fn ej_block_type(name : String) -> @llm.BlockType raise EventJsonError {
  match name {
    "text" => TextT
    "reasoning" => ReasoningT
    "image" => ImageT
    "file" => FileT
    "tool-call" => ToolCallT
    "tool-addition" => ToolAdditionT
    "tool-removal" => ToolRemovalT
    _ => raise EventJsonError("block type is not supported")
  }
}

///|
/// Encode one block kind tag.
fn ej_block_type_name(block_type : @llm.BlockType) -> String {
  match block_type {
    TextT => "text"
    ReasoningT => "reasoning"
    ImageT => "image"
    FileT => "file"
    ToolCallT => "tool-call"
    ToolAdditionT => "tool-addition"
    ToolRemovalT => "tool-removal"
  }
}

///|
/// Decode one content block.
fn ej_content_block(value : Json) -> @llm.ContentBlock raise EventJsonError {
  match @llm.content_block_from_json(value) {
    Some(block) => block
    None => raise EventJsonError("content block is not readable")
  }
}

///|
/// Decode one finish reason.
fn ej_finish_reason(value : Json) -> @llm.FinishReason raise EventJsonError {
  let fields = ej_object(value, "finish reason")
  let kind = ej_string(
    fields.get("kind").unwrap_or(Json::null()),
    "finish reason kind",
  )
  match kind {
    "stop" => Stop
    "tool-calls" => ToolCalls
    "max-tokens" => MaxTokens
    "aborted" =>
      Aborted(ej_llm_failure(fields.get("error").unwrap_or(Json::null())))
    "error" =>
      Error(ej_llm_failure(fields.get("error").unwrap_or(Json::null())))
    _ => raise EventJsonError("finish reason kind is not supported")
  }
}

///|
/// Encode one finish reason.
fn ej_finish_reason_to_json(reason : @llm.FinishReason) -> Json {
  match reason {
    Stop => Json::object({ "kind": Json::string("stop") })
    ToolCalls => Json::object({ "kind": Json::string("tool-calls") })
    MaxTokens => Json::object({ "kind": Json::string("max-tokens") })
    Aborted(error) =>
      Json::object({
        "kind": Json::string("aborted"),
        "error": ej_llm_failure_to_json(error),
      })
    Error(error) =>
      Json::object({
        "kind": Json::string("error"),
        "error": ej_llm_failure_to_json(error),
      })
  }
}

///|
/// Decode one opaque replay envelope, keeping both halves as JSON text.
fn ej_replay_envelope(value : Json) -> @llm.ReplayEnvelope raise EventJsonError {
  match value {
    Object(_) => ()
    _ => raise EventJsonError("replayState must be an object")
  }
  let fields = ej_object(value, "replayState")
  let blocks = match fields.get("blocks") {
    None => None
    Some(Array(blocks)) => {
      let encoded : Array[String] = []
      for block in blocks {
        encoded.push(block.stringify())
      }
      Some(encoded)
    }
    Some(_) => raise EventJsonError("replayState blocks must be an array")
  }
  {
    response: fields.get("response").unwrap_or(Json::null()).stringify(),
    blocks,
  }
}

///|
/// Encode one opaque replay envelope.
fn ej_replay_envelope_to_json(envelope : @llm.ReplayEnvelope) -> Json {
  let fields : Map[String, Json] = Map([])
  fields["response"] = ej_parse_or_string(envelope.response)
  match envelope.blocks {
    Some(blocks) => {
      let encoded : Array[Json] = []
      for block in blocks {
        encoded.push(ej_parse_or_string(block))
      }
      fields["blocks"] = Json::array(encoded)
    }
    None => ()
  }
  Json::object(fields)
}

///|
/// Read opaque JSON text back into a value, keeping it text when it is not
/// valid JSON or a lone `null` that stands for an absent member.
fn ej_parse_or_string(text : String) -> Json {
  let value = @json.parse(text) catch { _ => return Json::string(text) }
  match value {
    Null => Json::string(text)
    value => value
  }
}

// ---------------------------------------------------------------------------
// Request metadata

///|
/// Decode one epoch header.
fn ej_epoch_header(value : Json) -> EpochHeader raise EventJsonError {
  let fields = ej_object(value, "request header")
  {
    config: ej_call_config(fields.get("config").unwrap_or(Json::null())),
    adapter_defaults: match fields.get("adapterDefaults") {
      None => None
      Some(value) => Some(ej_adapter_defaults(value))
    },
    tools: match fields.get("tools") {
      None => None
      Some(Array(tools)) => {
        let decoded : Array[@llm.ToolSchema] = []
        for tool in tools {
          decoded.push(ej_tool_schema(tool))
        }
        Some(decoded)
      }
      Some(_) => raise EventJsonError("request header tools must be an array")
    },
  }
}

///|
/// Encode one epoch header.
fn ej_epoch_header_to_json(header : EpochHeader) -> Json {
  let fields : Map[String, Json] = {
    "config": ej_call_config_to_json(header.config),
  }
  match header.adapter_defaults {
    Some(defaults) =>
      fields["adapterDefaults"] = ej_adapter_defaults_to_json(defaults)
    None => ()
  }
  match header.tools {
    Some(tools) => {
      let encoded : Array[Json] = []
      for tool in tools {
        encoded.push(ej_tool_schema_to_json(tool))
      }
      fields["tools"] = Json::array(encoded)
    }
    None => ()
  }
  Json::object(fields)
}

///|
/// Decode one call configuration.
fn ej_call_config(value : Json) -> @llm.LlmCallConfig raise EventJsonError {
  let fields = ej_object(value, "call config")
  let stop = match fields.get("stop") {
    None => None
    Some(Array(stop)) => {
      let decoded : Array[String] = []
      for entry in stop {
        decoded.push(ej_string(entry, "call config stop"))
      }
      Some(decoded)
    }
    Some(_) => raise EventJsonError("call config stop must be an array")
  }
  {
    provider: ej_string(
      fields.get("provider").unwrap_or(Json::null()),
      "call config provider",
    ),
    model: ej_string(
      fields.get("model").unwrap_or(Json::null()),
      "call config model",
    ),
    reasoning_effort: match ej_opt_string(fields, "reasoningEffort") {
      Some(value) => Some(ej_reasoning_effort(value))
      None => None
    },
    temperature: match fields.get("temperature") {
      None => None
      Some(Number(number, ..)) => Some(number)
      Some(_) =>
        raise EventJsonError("call config temperature must be a number")
    },
    max_tokens: ej_opt_count(fields, "maxTokens"),
    stop,
  }
}

///|
/// Encode one call configuration.
fn ej_call_config_to_json(config : @llm.LlmCallConfig) -> Json {
  let fields : Map[String, Json] = {
    "provider": Json::string(config.provider),
    "model": Json::string(config.model),
  }
  match config.reasoning_effort {
    Some(effort) => fields["reasoningEffort"] = Json::string(effort.value)
    None => ()
  }
  match config.temperature {
    Some(temperature) => fields["temperature"] = Json::number(temperature)
    None => ()
  }
  ej_put_opt_int(fields, "maxTokens", config.max_tokens)
  match config.stop {
    Some(stop) => {
      let encoded : Array[Json] = []
      for entry in stop {
        encoded.push(Json::string(entry))
      }
      fields["stop"] = Json::array(encoded)
    }
    None => ()
  }
  Json::object(fields)
}

///|
/// Brand one reasoning-effort id read from the wire.
fn ej_reasoning_effort(value : String) -> @llm.ReasoningEffortId {
  @llm.reasoning_effort_id(value)
}

///|
/// Decode one adapter-defaults record.
fn ej_adapter_defaults(
  value : Json,
) -> @llm.LlmCallConfigAdapterDefaults raise EventJsonError {
  let fields = ej_object(value, "adapter defaults")
  {
    reasoning_effort: fields.get("reasoningEffort") is Some(True),
    max_tokens: fields.get("maxTokens") is Some(True),
  }
}

///|
/// Encode one adapter-defaults record.
fn ej_adapter_defaults_to_json(
  defaults : @llm.LlmCallConfigAdapterDefaults,
) -> Json {
  let fields : Map[String, Json] = Map([])
  if defaults.reasoning_effort {
    fields["reasoningEffort"] = Json::boolean(true)
  }
  if defaults.max_tokens {
    fields["maxTokens"] = Json::boolean(true)
  }
  Json::object(fields)
}

///|
/// Decode one declared tool schema.
fn ej_tool_schema(value : Json) -> @llm.ToolSchema raise EventJsonError {
  let fields = ej_object(value, "tool schema")
  {
    defer_loading: fields.get("deferLoading") is Some(True),
    name: ej_string(
      fields.get("name").unwrap_or(Json::null()),
      "tool schema name",
    ),
    description: ej_string(
      fields.get("description").unwrap_or(Json::null()),
      "tool schema description",
    ),
    parameters: fields.get("parameters").unwrap_or(Json::null()),
  }
}

///|
/// Encode one declared tool schema.
fn ej_tool_schema_to_json(schema : @llm.ToolSchema) -> Json {
  let fields : Map[String, Json] = {
    "name": Json::string(schema.name),
    "description": Json::string(schema.description),
    "parameters": schema.parameters,
  }
  if schema.defer_loading {
    fields["deferLoading"] = Json::boolean(true)
  }
  Json::object(fields)
}

///|
/// Decode one request-header reason.
fn ej_request_header_reason(
  value : Json,
) -> RequestHeaderReason raise EventJsonError {
  match ej_string(value, "request header reason") {
    "initial" => Initial
    "resume" => Resume
    "change" => Change
    "series" => Series
    _ => raise EventJsonError("request header reason is not supported")
  }
}

///|
/// Encode one request-header reason.
fn ej_request_header_reason_name(reason : RequestHeaderReason) -> String {
  match reason {
    Initial => "initial"
    Resume => "resume"
    Change => "change"
    Series => "series"
  }
}

///|
/// Decode one route metadata record.
fn ej_request_context(value : Json) -> RequestContext raise EventJsonError {
  let fields = ej_object(value, "request context")
  {
    provider: ej_string(
      fields.get("provider").unwrap_or(Json::null()),
      "request context provider",
    ),
    model: ej_string(
      fields.get("model").unwrap_or(Json::null()),
      "request context model",
    ),
    context_window: ej_opt_count(fields, "contextWindow"),
    system_prompt_update: match fields.get("systemPromptUpdate") {
      None => None
      Some(String("in-history")) => Some(InHistory)
      Some(_) =>
        raise EventJsonError(
          "request context systemPromptUpdate is not supported",
        )
    },
  }
}

///|
/// Encode one route metadata record.
fn ej_request_context_to_json(context : RequestContext) -> Json {
  let fields : Map[String, Json] = {
    "provider": Json::string(context.provider),
    "model": Json::string(context.model),
  }
  ej_put_opt_int(fields, "contextWindow", context.context_window)
  match context.system_prompt_update {
    Some(InHistory) => fields["systemPromptUpdate"] = Json::string("in-history")
    None => ()
  }
  Json::object(fields)
}

///|
/// Decode one inbox pending-list name.
fn ej_inbox_target(value : Json) -> InboxTarget raise EventJsonError {
  match ej_string(value, "inbox target") {
    "next-turn" => NextTurn
    "next-step" => NextStep
    _ => raise EventJsonError("inbox target is not supported")
  }
}
