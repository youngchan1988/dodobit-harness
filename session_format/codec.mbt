// Physical-row codec for released Session format v3.
//
// Ported from deepseek-harness
// `packages/session/session-format-v1-to-v2/src/codec.ts` (252 lines) and the
// v3 framing in `session-format-v2-to-v3/src/codec.ts` (94 lines). The v1-to-v2
// file is the physical frame both released versions share; it is ported here
// under its v3 spelling because this build only reads v3 logs.
//
// Deviations from the TS source, all deliberate:
// - v3's `createDecoder` wrapped a v2 decoder and re-validated each emitted
//   event. The port folds the two layers into one decoder: the v2 envelope
//   checks and the v3 admission checks run in the same `decode_row_raise`
//   call, sharing one `issue` slot. The observable policy is the one the TS
//   composition produced — framing errors are recoverable, structural
//   (`system/message`, retired `header.system`) and obsolete-PTC refusals are
//   hard, and the first recoverable issue is re-raised when a `turn/end` row
//   arrives.
// - `decodeSeqRanges` / `encodeSeqRanges` are not reused from the released
//   codec. `@session.encode_seq_ranges` is the same compressor and is reused
//   for writing (`types.mbt`); the reader keeps the released v2 checks
//   (uniqueness, `end < seq`, per-row entry budget) because
//   `@session.decode_seq_ranges` deliberately leaves those to its caller and
//   its budget default differs.
// - `surfaceOp` is decoded into `SessionFormatSurfaceOp` here instead of
//   surviving as borrowed JSON. The v3 reader validated the exact
//   `op`/`startSeq`/`endSeq` shape right after decoding, so a malformed marker
//   fails at this boundary rather than one call later; the recoverable/strict
//   policy and the resulting event set are unchanged.
// - `SessionFormatArtifactDecoder.decodeRow` emitted through a context object.
//   The port returns `Some(event)` for an accepted row and `None` for a row
//   dropped under `Recoverable`, which is the same information without a
//   callback object in the public shape.
// - `finish` uses the accepted inherited cut when an issue was recorded, as
//   the v3 wrapper did: a recoverable tail after the last `session/end-seed`
//   must not invent or lose an inherited marker that the accepted prefix
//   established.

///|
/// Physical header members.
let header_required_fields : Array[String] = [
  "type", "version", "id", "createdAt", "isSeeded", "delegationDepth",
]

///|
/// Physical header members that may be present.
let header_optional_fields : Array[String] = [
  "cwd", "parentSession", "origin", "agentPreset",
]

///|
/// Physical event members.
let event_required_fields : Array[String] = ["type", "seq", "time", "data"]

///|
/// Physical event members that may be present.
let event_optional_fields : Array[String] = [
  "ignorable", "sourceEventSeqs", "surfaceOp",
]

///|
/// Physical-row failure policy selected once for one restore.
/// Source: `types.ts:117` `SessionFormatRecovery`.
pub(all) enum SessionFormatRecovery {
  Strict
  Recoverable
} derive(Eq, Debug)

///|
/// Stateful physical-row decoder used by streaming restores.
/// Source: `types.ts:126` `SessionFormatArtifactDecoder`.
pub struct SessionFormatDecoder {
  header : SessionFormatHeader
  /// The admission generation this decoder applies: 3 for the released v3
  /// payload grammar, 4 for native v4 rows (whose payload grammar is
  /// `v4_admission.mbt`'s). The physical framing is shared.
  generation : Int
  recovery : SessionFormatRecovery
  known_event_types : Array[String]?
  mut row_index : Int
  mut event_count : Int
  mut inherited_event_count : Int?
  mut accepted_inherited_cut : Int?
  mut issue : SessionFormatError?
}

///|
/// Decode one physical header into body-independent logical metadata.
/// Source: `codec.ts:108` `decodePhysicalHeader` under the v3 version gate.
pub fn decode_header(
  value : Json,
) -> Result[SessionFormatHeader, SessionFormatError] {
  Ok(decode_header_raise(value)) catch {
    error => Err(error)
  }
}

///|
/// The raising body of `decode_header`.
fn decode_header_raise(
  value : Json,
) -> SessionFormatHeader raise SessionFormatError {
  let label = "format v3 physical header"
  let snapshot = snapshot_session_format_json(value, label)
  let record = json_record(snapshot, label)
  exact_keys(record, header_required_fields, header_optional_fields, label)
  let type_name = session_format_string(
    record.get("type").unwrap_or(Json::null()),
    label + " type",
  )
  let version = session_format_count(
    record.get("version").unwrap_or(Json::null()),
    label + " version",
  )
  if type_name != "session" || version != 3 {
    raise Invalid("expected format v3 physical Session header")
  }
  let id = session_format_string(
    record.get("id").unwrap_or(Json::null()),
    label + " id",
  )
  let created_at = session_format_count(
    record.get("createdAt").unwrap_or(Json::null()),
    label + " createdAt",
  )
  let delegation_depth = session_format_count(
    record.get("delegationDepth").unwrap_or(Json::null()),
    label + " delegationDepth",
  )
  let is_seeded = match record.get("isSeeded") {
    Some(True) => true
    Some(False) => false
    _ => raise Invalid(label + " isSeeded must be boolean")
  }
  let cwd = optional_string(record, "cwd", label)
  let parent_session = optional_string(record, "parentSession", label)
  let agent_preset = optional_string(record, "agentPreset", label)
  let origin = optional_string(record, "origin", label)
  let header : SessionFormatHeader = {
    version,
    id,
    created_at,
    cwd,
    parent_session,
    is_seeded,
    origin,
    delegation_depth,
    agent_preset,
  }
  assert_released_v3_header_raise(header)
  header
}

///|
/// An optional string member, rejecting a present non-string value.
fn optional_string(
  record : Map[String, Json],
  key : String,
  label : String,
) -> String? raise SessionFormatError {
  match record.get(key) {
    None => None
    Some(value) => Some(session_format_string(value, label + " " + key))
  }
}

///|
/// Create one row-at-a-time decoder with an explicit failure policy.
/// Source: `codec.ts:124` `createDecoder`.
pub fn create_decoder(
  header_value : Json,
  recovery : SessionFormatRecovery,
  known_event_types? : Array[String],
) -> Result[SessionFormatDecoder, SessionFormatError] {
  Ok(create_decoder_raise(header_value, recovery, known_event_types)) catch {
    error => Err(error)
  }
}

///|
/// The raising body of `create_decoder`.
fn create_decoder_raise(
  header_value : Json,
  recovery : SessionFormatRecovery,
  known_event_types : Array[String]?,
) -> SessionFormatDecoder raise SessionFormatError {
  {
    header: decode_header_raise(header_value),
    generation: 3,
    recovery,
    known_event_types,
    row_index: 0,
    event_count: 0,
    inherited_event_count: None,
    accepted_inherited_cut: None,
    issue: None,
  }
}

///|
/// Decode one physical row in file order.
///
/// Returns `Some(event)` for an accepted row and `None` for a row the
/// `Recoverable` policy dropped.
/// Source: `codec.ts:130` `decodeRow` composed with the v3 wrapper.
pub fn SessionFormatDecoder::decode_row(
  self : SessionFormatDecoder,
  row : Json,
) -> Result[SessionFormatEvent?, SessionFormatError] {
  Ok(self.decode_row_raise(row, "format v3")) catch {
    error => Err(error)
  }
}

///|
/// The raising body of `decode_row`.
///
/// `format_label` names the generation every diagnostic on this path reports.
/// The v4 wrapper reuses the released physical decoder, so it passes
/// `"format v4"` rather than inheriting the released wording.
fn SessionFormatDecoder::decode_row_raise(
  self : SessionFormatDecoder,
  row : Json,
  format_label : String,
) -> SessionFormatEvent? raise SessionFormatError {
  // Hard admission: a structural violation is not a recoverable tail, and an
  // obsolete required PTC tag is an unsupported log, not corruption.
  if self.generation == 3 {
    assert_v3_row_admission_raise(row, format_label)
  } else {
    assert_v4_row_admission_raise(row, self.known_event_types)
  }
  let current_row = self.row_index
  self.row_index = self.row_index + 1
  let event = match decode_event_row_result(row, current_row, format_label) {
    Ok(event) => event
    Err(error) =>
      match self.recovery {
        Strict => raise error
        Recoverable => {
          if self.issue is None {
            self.issue = Some(error)
          }
          return None
        }
      }
  }
  match self.issue {
    Some(issue) =>
      if event.type_ == "turn/end" {
        raise issue
      } else {
        return None
      }
    None => ()
  }
  if event.seq != self.event_count {
    let gap = Invalid(
      format_label +
      " row " +
      current_row.to_string() +
      " has seq gap (expected " +
      self.event_count.to_string() +
      ", got " +
      event.seq.to_string() +
      ")",
    )
    match self.recovery {
      Strict => raise gap
      Recoverable => {
        self.issue = Some(gap)
        if event.type_ == "turn/end" {
          raise gap
        }
        return None
      }
    }
  }
  self.event_count = self.event_count + 1
  if self.generation == 3 {
    assert_v3_event_admission_raise(event)
  }
  if self.issue is None {
    let admission = if self.generation == 3 {
      check_v3_event(event, self.known_event_types)
    } else {
      check_v4_event(event)
    }
    match admission {
      Ok(_) => ()
      Err(error) =>
        match self.recovery {
          Strict => raise error
          Recoverable => self.issue = Some(error)
        }
    }
  }
  match self.issue {
    Some(issue) =>
      if event.type_ == "turn/end" {
        raise issue
      } else {
        return None
      }
    None => ()
  }
  if event.type_ == "session/end-seed" {
    let data = json_record(
      event.data,
      "session/end-seed " + event.seq.to_string() + " data",
    )
    if data.get("inherited") is Some(True) {
      self.accepted_inherited_cut = Some(event.seq)
      self.inherited_event_count = Some(event.seq)
    }
  }
  Some(event)
}

///|
/// Source-event decoding reduced to `Result`.
fn decode_event_row_result(
  row : Json,
  row_index : Int,
  format_label : String,
) -> Result[SessionFormatEvent, SessionFormatError] {
  Ok(decode_event_row(row, row_index, format_label)) catch {
    error => Err(error)
  }
}

///|
/// One v4 envelope check reduced to `Result`. The v4 payload grammar runs as
/// hard row admission before the physical row is decoded.
fn check_v4_event(
  event : SessionFormatEvent,
) -> Result[Unit, SessionFormatError] {
  Ok(assert_event_envelope_raise(event, "format v4")) catch {
    error => Err(error)
  }
}

///|
/// One v3 admission check reduced to `Result`, used where the decoder applies
/// its own recovery policy instead of reporting the failure directly.
fn check_v3_event(
  event : SessionFormatEvent,
  known_event_types : Array[String]?,
) -> Result[Unit, SessionFormatError] {
  Ok(assert_v3_event_raise(event, known_event_types)) catch {
    error => Err(error)
  }
}

///|
/// Finish row validation and return the exact inherited cut.
/// Source: `codec.ts:162` `finish` and the v3 wrapper's `finish`.
pub fn SessionFormatDecoder::finish(
  self : SessionFormatDecoder,
) -> Result[Int, SessionFormatError] {
  Ok(self.finish_raise("format v3")) catch {
    error => Err(error)
  }
}

///|
/// The raising body of `finish`, reporting `format_label` as its generation.
fn SessionFormatDecoder::finish_raise(
  self : SessionFormatDecoder,
  format_label : String,
) -> Int raise SessionFormatError {
  match self.issue {
    Some(_) =>
      // A recoverable tail may have dropped the marker row too, so the
      // accepted cut is the only one the correction can rely on.
      match self.accepted_inherited_cut {
        Some(cut) => {
          if !self.header.is_seeded {
            raise Invalid(
              format_label +
              " unseeded Session contains an inherited end-seed marker",
            )
          }
          cut
        }
        None => {
          if self.header.is_seeded {
            raise Invalid(
              format_label +
              " seeded Session lacks an accepted inherited end-seed marker",
            )
          }
          0
        }
      }
    None =>
      match self.inherited_event_count {
        Some(cut) => {
          if !self.header.is_seeded {
            raise Invalid(
              format_label +
              " unseeded Session contains an inherited end-seed marker",
            )
          }
          cut
        }
        None => {
          if self.header.is_seeded {
            raise Invalid(
              format_label +
              " seeded Session lacks an inherited end-seed marker",
            )
          }
          0
        }
      }
  }
}

///|
/// Decode one complete artifact from a physical header and its rows. This is
/// the convenience shape the codec spec uses; streaming callers drive
/// `create_decoder` directly.
pub fn decode_artifact(
  header_value : Json,
  rows : Array[Json],
  recovery : SessionFormatRecovery,
  known_event_types? : Array[String],
) -> Result[SessionFormatArtifact, SessionFormatError] {
  Ok(decode_artifact_raise(header_value, rows, recovery, known_event_types)) catch {
    error => Err(error)
  }
}

///|
/// The raising body of `decode_artifact`.
fn decode_artifact_raise(
  header_value : Json,
  rows : Array[Json],
  recovery : SessionFormatRecovery,
  known_event_types : Array[String]?,
) -> SessionFormatArtifact raise SessionFormatError {
  let decoder = create_decoder_raise(header_value, recovery, known_event_types)
  let events : Array[SessionFormatEvent] = []
  for row in rows {
    match decoder.decode_row_raise(row, "format v3") {
      Some(event) => events.push(event)
      None => ()
    }
  }
  {
    header: decoder.header,
    inherited_event_count: decoder.finish_raise("format v3"),
    events,
  }
}

// ---------------------------------------------------------------------------
// Row admission

///|
/// Validate the v3 framing rules that a recoverable restore may not skip.
/// Source: `codec.ts:78` `assertV3RowAdmission`.
fn assert_v3_row_admission_raise(
  row : Json,
  format_label : String,
) -> Unit raise SessionFormatError {
  assert_v3_structural_row_json(row)
  let entries = match row {
    Object(entries) => entries
    _ => return
  }
  let type_name = match entries.get("type") {
    Some(String(type_name)) => type_name
    _ => return
  }
  if !is_obsolete_ptc_type(type_name) {
    return
  }
  if entries.get("ignorable") is Some(True) {
    return
  }
  let seq = match entries.get("seq") {
    Some(Number(value, ..)) => value.to_int()
    _ => 0
  }
  raise Unsupported(
    format_label +
    " contains unknown event type " +
    json_quote(type_name) +
    " at seq " +
    seq.to_string(),
  )
}

// ---------------------------------------------------------------------------
// Row decoding

///|
/// Decode one physical event row.
/// Source: `codec.ts:169` `decodeEvent`.
fn decode_event_row(
  row : Json,
  row_index : Int,
  format_label : String,
) -> SessionFormatEvent raise SessionFormatError {
  let label = format_label + " row " + row_index.to_string()
  let record = json_record(row, label)
  for key in event_required_fields {
    if !record.contains(key) {
      raise Invalid(label + " lacks required field " + key)
    }
  }
  for key, _ in record {
    if !event_required_fields.contains(key) &&
      !event_optional_fields.contains(key) {
      raise Invalid(label + " has unexpected field " + key)
    }
  }
  let type_name = session_format_string(
    record.get("type").unwrap_or(Json::null()),
    label + " type",
  )
  let seq = session_format_count(
    record.get("seq").unwrap_or(Json::null()),
    label + " seq",
  )
  let time = session_format_safe_integer(
    record.get("time").unwrap_or(Json::null()),
    label + " time",
  )
  let data = record.get("data").unwrap_or(Json::null())
  let ignorable = match record.get("ignorable") {
    None => false
    Some(True) => true
    Some(_) => raise Invalid(label + " ignorable must be true when present")
  }
  let surface_op = match record.get("surfaceOp") {
    None => None
    Some(String("append")) => Some(Append)
    Some(Object(operation)) => {
      exact_keys(
        operation,
        ["op", "startSeq", "endSeq"],
        no_optional_fields,
        label + " surfaceOp",
      )
      let name = session_format_string(
        operation.get("op").unwrap_or(Json::null()),
        label + " surfaceOp op",
      )
      if name != "replace" {
        raise Invalid(label + " surfaceOp op must be \"replace\"")
      }
      Some(
        Replace(
          start_seq=session_format_count(
            operation.get("startSeq").unwrap_or(Json::null()),
            label + " surfaceOp startSeq",
          ),
          end_seq=session_format_count(
            operation.get("endSeq").unwrap_or(Json::null()),
            label + " surfaceOp endSeq",
          ),
        ),
      )
    }
    Some(_) =>
      raise Invalid(
        label + " surfaceOp must be \"append\" or a replacement object",
      )
  }
  let source_event_seqs = match record.get("sourceEventSeqs") {
    None => None
    Some(value) => Some(decode_source_event_ranges(value, seq))
  }
  {
    type_: type_name,
    seq,
    time,
    data,
    ignorable,
    source_event_seqs,
    surface_op,
  }
}

///|
/// Expand stored source-event runs under the released v2 rules.
/// Source: `codec.ts:214` `decodeSeqRanges`.
fn decode_source_event_ranges(
  value : Json,
  max_entries : Int,
) -> Array[Int] raise SessionFormatError {
  let entries = match value {
    Array(entries) => entries
    _ => raise Invalid("sourceEventSeqs must be an array")
  }
  let output : Array[Int] = []
  let mut has_range = false
  for entry in entries {
    match entry {
      Number(_, ..) =>
        output.push(session_format_count(entry, "sourceEventSeqs member"))
      Array(pair) => {
        if pair.length() != 2 {
          raise Invalid("sourceEventSeqs range must be a [start, end] pair")
        }
        let start = session_format_count(pair[0], "sourceEventSeqs range start")
        let end = session_format_count(pair[1], "sourceEventSeqs range end")
        if start > end ||
          end >= max_entries ||
          end - start + 1 > max_entries - output.length() {
          raise Invalid("sourceEventSeqs range exceeds its event seq")
        }
        for current in start..<=end {
          output.push(current)
        }
        has_range = true
      }
      _ => {
        let _ = session_format_count(entry, "sourceEventSeqs member")
        ()
      }
    }
  }
  let seen : Array[Int] = []
  for source in output {
    if source >= max_entries || seen.contains(source) {
      raise Invalid("sourceEventSeqs ranges must contain unique earlier seqs")
    }
    seen.push(source)
  }
  if has_range && !strictly_increasing(output) {
    raise Invalid("sourceEventSeqs ranges must be strictly increasing")
  }
  output
}

///|
/// Whether the values are strictly increasing.
fn strictly_increasing(values : Array[Int]) -> Bool {
  for index, value in values {
    if index > 0 && value <= values[index - 1] {
      return false
    }
  }
  true
}
