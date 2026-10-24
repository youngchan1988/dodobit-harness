// Format v4 framing: the released physical rows plus native v4 row admission.
//
// Ported from deepseek-harness
// `packages/session/session-format-v3-to-v4/src/codec.ts` (75 lines).
//
// Deviations from the TS source, all deliberate:
// - TS extends the v2 codec with a spread of the decoder and re-labels the
//   header version. The port wraps the released decoder this package already
//   has in `SessionFormatV4Decoder`, so the v4 reader cannot accidentally
//   bypass the v3 framing checks it reuses — the wrapper exposes only the
//   three operations the TS object overrides.
// - `assertV4RowAdmission` runs before the wrapped decoder sees the row, which
//   is the order `codec.ts:33` composes. A v4 admission failure is therefore
//   hard even under `Recoverable`, exactly as the TS `decodeRow` wrapper is.
// - Every diagnostic the v4 reader reports uses v4 wording. The released
//   physical-frame checks the wrapper reuses are parameterised by format label
//   (`codec.mbt`), so `decode_row` and `finish` relay their findings under the
//   v4 label rather than the released one; the rules the v4 layer adds report
//   their v4 text from `v4_admission.mbt` as before.

///|
/// One v4 decoder: the released physical decoder plus v4 admission.
/// Source: `codec.ts:26` `createDecoder`'s returned object.
pub struct SessionFormatV4Decoder {
  inner : SessionFormatDecoder
}

///|
/// Logical metadata with the native v4 version.
/// Source: `codec.ts:30` `header` spread and re-label.
pub fn SessionFormatV4Decoder::header(
  self : SessionFormatV4Decoder,
) -> SessionFormatHeader {
  self.inner.header
}

///|
/// Decode one physical v4 row.
/// Source: `codec.ts:31` `decodeRow`.
pub fn SessionFormatV4Decoder::decode_row(
  self : SessionFormatV4Decoder,
  row : Json,
) -> Result[SessionFormatEvent?, SessionFormatError] {
  Ok(self.decode_row_raise(row)) catch {
    error => Err(error)
  }
}

///|
/// The raising body of `decode_row`.
fn SessionFormatV4Decoder::decode_row_raise(
  self : SessionFormatV4Decoder,
  row : Json,
) -> SessionFormatEvent? raise SessionFormatError {
  assert_v4_row_admission_raise(row, self.inner.known_event_types)
  self.inner.decode_row_raise(row, "format v4")
}

///|
/// Finish row validation and return the exact inherited cut.
/// Source: `codec.ts:37` the wrapped `finish`.
pub fn SessionFormatV4Decoder::finish(
  self : SessionFormatV4Decoder,
) -> Result[Int, SessionFormatError] {
  Ok(self.finish_raise()) catch {
    error => Err(error)
  }
}

///|
/// The raising body of `finish`.
fn SessionFormatV4Decoder::finish_raise(
  self : SessionFormatV4Decoder,
) -> Int raise SessionFormatError {
  self.inner.finish_raise("format v4")
}

///|
/// Create one row-at-a-time v4 decoder with an explicit failure policy.
/// Source: `codec.ts:26` `createDecoder`.
pub fn create_v4_decoder(
  header_value : Json,
  recovery : SessionFormatRecovery,
  known_event_types? : Array[String],
) -> Result[SessionFormatV4Decoder, SessionFormatError] {
  Ok(create_v4_decoder_raise(header_value, recovery, known_event_types)) catch {
    error => Err(error)
  }
}

///|
/// The raising body of `create_v4_decoder`.
fn create_v4_decoder_raise(
  header_value : Json,
  recovery : SessionFormatRecovery,
  known_event_types : Array[String]?,
) -> SessionFormatV4Decoder raise SessionFormatError {
  {
    inner: {
      header: decode_v4_header_raise(header_value),
      generation: 4,
      recovery,
      known_event_types,
      row_index: 0,
      event_count: 0,
      inherited_event_count: None,
      accepted_inherited_cut: None,
      issue: None,
    },
  }
}

///|
/// Encode one logical v4 event as its physical row.
/// Source: `codec.ts:50` `encodeEvent`.
pub fn encode_v4_event(
  event : SessionFormatEvent,
) -> Result[Json, SessionFormatError] {
  Ok(encode_v4_event_raise(event)) catch {
    error => Err(error)
  }
}

///|
/// The raising body of `encode_v4_event`.
///
/// An ignorable developer payload is validated explicitly before row
/// admission, because row admission defers it to a reader that knows the
/// vocabulary — the writer always knows it.
fn encode_v4_event_raise(
  event : SessionFormatEvent,
) -> Json raise SessionFormatError {
  if event.type_ == "developer/message" && event.ignorable {
    assert_v4_developer_data_raise(event.type_, event.data)
    assert_v4_retired_syntax_raise(row_json_of_event(event))
  }
  assert_v4_row_admission_raise(row_json_of_event(event), None)
  encode_event_envelope_raise(event)
}
