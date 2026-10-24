// Logical Session metadata and one decoded logical event.
//
// Ported from deepseek-harness
// `packages/session/session-format/src/types.ts` (230 lines, format v3 subset).
//
// Deviations from the TS source, all deliberate:
// - TS `SessionFormatHeader` and `SessionFormatEvent` are JSON records plus
//   declared members, so an unknown member survives decoding and re-encoding
//   unless the codec's exact-key check rejected it first. The port uses closed
//   structs: the physical envelope is strict (`codec.mbt` rejects any member
//   outside the admitted set), and an unknown member would have no field to
//   live in anyway. The closed shape is what makes "decode then encode is
//   field-identical" a compile-time total function rather than a claim about
//   spread semantics.
// - `SessionFormatJsonValue` / `SessionFormatJsonObject` are the built-in `Json`
//   (`util/values.mbt` records the same choice), and `SURFACE_TYPES` /
//   `EVENT_KEYS` live next to the checks that use them in `v3_admission.mbt`.
// - TS models `surfaceOp` as the borrowed JSON value `'append'` or
//   `{ op: 'replace', startSeq, endSeq }`. The port's `SessionFormatSurfaceOp`
//   variant makes the two admitted shapes unrepresentable; `encoder`/`decoder`
//   are the only places the wire spelling appears.
// - `ignorable?: true` is a `Bool` here. `false` and "absent" collapse to the
//   same value, and `encode_event` omits the member for `false`, which is
//   exactly the released encoder's rule; `decode_row` still rejects an
//   explicitly `false` member because it reads the raw JSON.
// - `SessionFormatArtifact.inheritedEventCount` is a plain `Int` even though
//   the codec knows the cut only after `finish`; the decoder's `finish` is what
//   produces it, and an artifact cannot exist before that call returns.
// - Only the v3 generation is modelled. The migration interfaces of `types.ts`
//   are reduced to the single adjacent edge `chain.mbt` compiles.

///|
/// A surface transition stored on a message-producing event.
///
/// Source: `types.ts:439` `SurfaceOp` (the v3 spelling keeps `startSeq` /
/// `endSeq`; the v2 spelling `start` / `end` is a migration detail owned by
/// `session-format-v3-to-v4`, not by this package).
pub(all) enum SessionFormatSurfaceOp {
  Append
  Replace(start_seq~ : Int, end_seq~ : Int)
} derive(Eq, Debug)

///|
/// Logical Session metadata shared by supported historical and current formats.
/// Source: `types.ts:19` `SessionFormatHeader`.
pub(all) struct SessionFormatHeader {
  version : Int
  id : String
  created_at : Int
  cwd : String?
  parent_session : String?
  is_seeded : Bool
  origin : String?
  delegation_depth : Int
  agent_preset : String?
} derive(Eq, Debug)

///|
/// One decoded logical Session event.
/// Source: `types.ts:32` `SessionFormatEvent`.
pub(all) struct SessionFormatEvent {
  type_ : String
  seq : Int
  time : Int
  data : Json
  ignorable : Bool
  source_event_seqs : Array[Int]?
  surface_op : SessionFormatSurfaceOp?
} derive(Eq, Debug)

///|
/// One detached complete logical Session artifact.
/// Source: `types.ts:41` `SessionFormatArtifact`.
pub(all) struct SessionFormatArtifact {
  header : SessionFormatHeader
  /// Exact inherited prefix length, available only after a body read.
  inherited_event_count : Int
  events : Array[SessionFormatEvent]
} derive(Eq, Debug)

///|
/// One JSON integer for an `Int` coordinate.
fn json_int(value : Int) -> Json {
  Json::number(value.to_double())
}

///|
/// The physical header image of one logical header. `type` precedes the
/// logical members because every released writer emits it first; `Json`'s
/// object equality is key-order independent, so this only affects readability.
/// Source: `session-format-v1-to-v2/src/codec.ts:181` `encodeHeader`.
pub fn encode_header(
  header : SessionFormatHeader,
  inherited_event_count : Int,
) -> Result[Json, SessionFormatError] {
  Ok(encode_header_raise(header, inherited_event_count)) catch {
    error => Err(error)
  }
}

///|
/// The raising body of `encode_header`.
fn encode_header_raise(
  header : SessionFormatHeader,
  inherited_event_count : Int,
) -> Json raise SessionFormatError {
  assert_released_v3_header_raise(header)
  if inherited_event_count < 0 {
    raise Invalid(
      "format v3 inherited event count must be a non-negative safe integer",
    )
  }
  if !header.is_seeded && inherited_event_count != 0 {
    raise Invalid("unseeded format v3 Session has inherited events")
  }
  let fields : Map[String, Json] = {
    "type": Json::string("session"),
    "version": json_int(header.version),
    "id": Json::string(header.id),
    "createdAt": json_int(header.created_at),
    "isSeeded": Json::boolean(header.is_seeded),
    "delegationDepth": json_int(header.delegation_depth),
  }
  match header.cwd {
    Some(value) => fields["cwd"] = Json::string(value)
    None => ()
  }
  match header.parent_session {
    Some(value) => fields["parentSession"] = Json::string(value)
    None => ()
  }
  match header.origin {
    Some(value) => fields["origin"] = Json::string(value)
    None => ()
  }
  match header.agent_preset {
    Some(value) => fields["agentPreset"] = Json::string(value)
    None => ()
  }
  Json::object(fields)
}

///|
/// The physical event image of one logical event.
///
/// Source: `session-format-v1-to-v2/src/codec.ts:198` `encodeSourceEventRanges`
/// and `:250` `encodeSeqRanges`; `sourceEventSeqs` is stored as scalar-or-pair
/// runs so a dense reference list does not repeat every member.
pub fn encode_event(
  event : SessionFormatEvent,
) -> Result[Json, SessionFormatError] {
  Ok(encode_event_raise(event)) catch {
    error => Err(error)
  }
}

///|
/// The raising body of `encode_event`. The released v3 encoder refuses an
/// event that its own reader would later refuse, so a writer cannot emit
/// corruption the reader has to recover from.
fn encode_event_raise(
  event : SessionFormatEvent,
) -> Json raise SessionFormatError {
  assert_v3_event_admission_raise(event)
  assert_v3_event_raise(event, None)
  encode_event_envelope_raise(event)
}

///|
/// Frame one logical event as its physical row without applying a
/// representation's payload grammar. The v3 writer above adds the v3 grammar;
/// the v4 writer adds v4 admission in `codec_v4.mbt`.
fn encode_event_envelope_raise(event : SessionFormatEvent) -> Json {
  let fields : Map[String, Json] = {
    "type": Json::string(event.type_),
    "seq": json_int(event.seq),
    "time": json_int(event.time),
    "data": event.data,
  }
  if event.ignorable {
    fields["ignorable"] = Json::boolean(true)
  }
  match event.source_event_seqs {
    Some(seqs) => fields["sourceEventSeqs"] = encode_seq_ranges_json(seqs)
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
/// Store strictly increasing references as scalar-or-pair runs.
/// Source: `session-format-v1-to-v2/src/codec.ts:250` `encodeSeqRanges`.
///
/// `@session.encode_seq_ranges` already implements the "non-increasing input
/// keeps its scalar form" rule and the "three or more consecutive values
/// become one pair" threshold.
fn encode_seq_ranges_json(values : Array[Int]) -> Json {
  let encoded : Array[Json] = []
  for entry in @session.encode_seq_ranges(values) {
    match entry {
      Single(value) => encoded.push(json_int(value))
      Range(start, end) =>
        encoded.push(Json::array([json_int(start), json_int(end)]))
    }
  }
  Json::array(encoded)
}
