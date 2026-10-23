// Remap released v3 local event references after interrupted-turn insertion.
//
// Ported from deepseek-harness
// `packages/session/session-format-v3-to-v4/src/references.ts` (68 lines).
//
// Deviations from the TS source, all deliberate:
// - The envelope is a closed struct, so `surfaceOp` arrives as the typed
//   `SessionFormatSurfaceOp` instead of borrowed JSON. Only the `replace`
//   endpoints are references; `append` carries none, and that is now
//   unrepresentable rather than checked.
// - TS returns the input event when `seq === event.seq` (nothing shifted).
//   The port does the same, which keeps an event whose references all still
//   point at the same positions out of a needless rebuild.
// - `surfaceOp` and `sourceEventSeqs` are rebuilt only when present, so an
//   absent member stays absent rather than becoming `null`.

///|
/// Require one reference container.
/// Source: `references.ts:7` `object`.
fn reference_container_raise(
  value : Json?,
) -> Map[String, Json] raise SessionFormatError {
  match value {
    Some(Object(entries)) => entries
    _ => raise Invalid("V3 event reference container must be an object")
  }
}

///|
/// Translate one earlier source position to its target position.
/// Source: `references.ts:17` `reference`.
fn remap_reference_raise(
  value : Json?,
  source_seq : Int,
  mapping : Array[Int],
) -> Int raise SessionFormatError {
  let source = session_format_count(
    value.unwrap_or(Json::null()),
    "V3 source event reference",
  )
  if source >= source_seq || source >= mapping.length() {
    raise Invalid("V3 reference must name an earlier source event")
  }
  mapping[source]
}

///|
/// Translate a typed list of earlier source positions.
fn remap_reference_list_raise(
  values : Array[Int],
  source_seq : Int,
  mapping : Array[Int],
) -> Array[Int] raise SessionFormatError {
  let remapped : Array[Int] = []
  for value in values {
    remapped.push(
      remap_reference_raise(Some(json_int(value)), source_seq, mapping),
    )
  }
  remapped
}

///|
/// Translate a JSON array of earlier source positions.
/// Source: `references.ts:23` `references`.
fn remap_references_raise(
  value : Json?,
  source_seq : Int,
  mapping : Array[Int],
) -> Array[Int] raise SessionFormatError {
  let items = match value {
    Some(Array(items)) => items
    _ => raise Invalid("V3 event references must be an array")
  }
  let remapped : Array[Int] = []
  for item in items {
    remapped.push(remap_reference_raise(Some(item), source_seq, mapping))
  }
  remapped
}

///|
/// Store a typed list of positions as JSON integers.
fn json_seq_list(values : Array[Int]) -> Json {
  let items : Array[Json] = []
  for value in values {
    items.push(json_int(value))
  }
  Json::array(items)
}

///|
/// Remap first-party local references, retaining generation-qualified captures
/// and numeric payloads.
/// Source: `references.ts:30` `remapV3References`.
///
/// `seq` is the target position of `event`; `mapping` holds the target
/// positions of every earlier source event.
pub fn remap_v3_references(
  event : SessionFormatEvent,
  seq : Int,
  mapping : Array[Int],
) -> Result[SessionFormatEvent, SessionFormatError] {
  Ok(remap_v3_references_raise(event, seq, mapping)) catch {
    error => Err(error)
  }
}

///|
/// The raising body of `remap_v3_references`.
fn remap_v3_references_raise(
  event : SessionFormatEvent,
  seq : Int,
  mapping : Array[Int],
) -> SessionFormatEvent raise SessionFormatError {
  if seq == event.seq {
    return event
  }
  let mut data = event.data
  if event.type_ == "command/done" {
    let source = reference_container_raise(Some(data))
    if source.contains("sourceEventSeq") {
      let target = remap_reference_raise(
        source.get("sourceEventSeq"),
        event.seq,
        mapping,
      )
      data = Json::object(
        json_record_with(source, "sourceEventSeq", json_int(target)),
      )
    }
  } else if event.type_ == "compaction/summary" ||
    event.type_ == "compaction/prune" {
    let source = reference_container_raise(Some(data))
    let range = reference_container_raise(source.get("shadowedRange"))
    let remapped_range : Map[String, Json] = {
      "start": json_int(
        remap_reference_raise(range.get("start"), event.seq, mapping),
      ),
      "end": json_int(
        remap_reference_raise(range.get("end"), event.seq, mapping),
      ),
    }
    let remapped = json_record_with(
      source,
      "shadowedRange",
      Json::object(remapped_range),
    )
    remapped["shadowedSeqs"] = json_seq_list(
      remap_references_raise(source.get("shadowedSeqs"), event.seq, mapping),
    )
    data = Json::object(remapped)
  } else if event.type_ == "session/title" ||
    event.type_ == "session/title-llm-request" {
    let source = reference_container_raise(Some(data))
    let remapped = json_record_with(
      source,
      "messageSeqs",
      json_seq_list(
        remap_references_raise(source.get("messageSeqs"), event.seq, mapping),
      ),
    )
    data = Json::object(remapped)
  } else if event.type_ == "image/offload" {
    let source = reference_container_raise(Some(data))
    let targets = match source.get("targets") {
      Some(Array(targets)) => targets
      _ => raise Invalid("V3 image offload targets must be an array")
    }
    let remapped : Array[Json] = []
    for value in targets {
      let target = reference_container_raise(Some(value))
      let target_seq = remap_reference_raise(
        target.get("seq"),
        event.seq,
        mapping,
      )
      remapped.push(
        Json::object(json_record_with(target, "seq", json_int(target_seq))),
      )
    }
    data = Json::object(
      json_record_with(source, "targets", Json::array(remapped)),
    )
  }
  let source_event_seqs = match event.source_event_seqs {
    Some(values) => Some(remap_reference_list_raise(values, event.seq, mapping))
    None => None
  }
  let surface_op = match event.surface_op {
    Some(Replace(start_seq~, end_seq~)) =>
      Some(
        Replace(
          start_seq=remap_reference_raise(
            Some(json_int(start_seq)),
            event.seq,
            mapping,
          ),
          end_seq=remap_reference_raise(
            Some(json_int(end_seq)),
            event.seq,
            mapping,
          ),
        ),
      )
    Some(Append) => Some(Append)
    None => None
  }
  { ..event, seq, data, source_event_seqs, surface_op, }
}
