// Request-header reconstruction over full `request/header` session events.
// Anyone holding a session log reconstructs the `EpochHeader` any request was
// built under by taking the latest canonical snapshot; the loop uses the same
// equality helper to avoid logging unchanged headers.
//
// Ported from deepseek-harness
// `packages/core/session/src/request-header.ts` (69 lines).
//
// Deviations from the TS source:
// - `canonicalHeader` returns a fresh record rather than spreading the input.
//   The TS object spread drops `undefined`-valued fields, which is how an empty
//   optional field becomes absence; the port builds the record field by field,
//   so the same normalization is explicit.
// - `headerEquals` is exported as a function for call-site parity with the TS
//   spec, but the comparison itself lives on `Eq for EpochHeader`
//   (`types.mbt`), which is what `==` and every collection use.
// - `foldRequestHeader`'s optional `from` is `EpochHeader?`; `None` is the TS
//   argument being omitted.

///|
/// Normalize a header to canonical form: an empty tool list becomes an absent
/// field, matching how requests are built, and adapter defaults are kept only
/// when at least one flag is set. Logging, folding, and comparison use this one
/// representation.
/// Source: `request-header.ts:21` `canonicalHeader`.
pub fn canonical_header(header : EpochHeader) -> EpochHeader {
  let adapter_defaults = match header.adapter_defaults {
    Some(record) if record.reasoning_effort || record.max_tokens => Some(record)
    _ => None
  }
  let tools = match header.tools {
    Some(schemas) if schemas.length() > 0 => Some(schemas)
    _ => None
  }
  { config: header.config, adapter_defaults, tools, }
}

///|
/// Field-wise equality over canonical headers. Tool schemas compare in order.
/// Source: `request-header.ts:43` `headerEquals`.
pub fn header_equals(a : EpochHeader, b : EpochHeader) -> Bool {
  a == b
}

///|
/// Fold the header events of a log (or any prefix) into the `EpochHeader` in
/// force after the last snapshot. Non-header events are skipped. This is the
/// pure offline reconstruction path; the live session tracks the same fold
/// incrementally.
/// Source: `request-header.ts:63` `foldRequestHeader`.
pub fn fold_request_header(
  events : Array[SessionEvent],
  from? : EpochHeader,
) -> EpochHeader? {
  let mut state : EpochHeader? = from
  for event in events {
    match event.data {
      RequestHeader(data) => state = Some(canonical_header(data.header))
      _ => ()
    }
  }
  state
}
