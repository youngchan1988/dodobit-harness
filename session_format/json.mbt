// Lossless JSON admission helpers for the durable Session boundary.
//
// Ported from deepseek-harness
// `packages/session/session-format/src/json.ts` (94 lines).
//
// Deviations from the TS source:
// - `snapshotSessionFormatJson` / `snapshotSessionFormatHeader` delegate to
//   `@util.snapshot_json_value`, the repository's single lossless-JSON walk.
//   TS rejects `undefined`, functions, symbols, sparse arrays and non-plain
//   prototypes by walking foreign values; a typed `Json` cannot carry them, so
//   the port keeps only the checks the type does not already enforce (finite
//   numbers, no negative zero, acyclic containers).
// - TS's `deepFreeze` has no counterpart (`util/values.mbt` records why); the
//   snapshot is a detached copy, which is the property the codec actually
//   needs.
// - TS detects negative zero with `Object.is(value, -0)`. The port reads the
//   sign back from the reciprocal (`1.0 / -0.0` is negative infinity) because
//   `-0.0 == 0.0` in IEEE 754.
// - `Number.isSafeInteger` is checked against MoonBit's `Int` range: the
//   physical rows this port decodes index arrays, so a coordinate outside an
//   `Int` cannot be represented at all.

///|
/// Require a non-negative safe integer without the JSON-unstable negative zero.
/// Source: `json.ts:25` `sessionFormatCount`.
fn session_format_count(
  value : Json,
  label : String,
) -> Int raise SessionFormatError {
  match value {
    Number(number, ..) => {
      if number.is_nan() || number.is_inf() || number < 0.0 {
        raise Invalid(label + " must be a non-negative safe integer")
      }
      if number == 0.0 && 1.0 / number < 0.0 {
        raise Invalid(label + " must be a non-negative safe integer")
      }
      if number > 2147483647.0 {
        raise Invalid(label + " must be a non-negative safe integer")
      }
      let count = number.to_int()
      if count.to_double() != number {
        raise Invalid(label + " must be a non-negative safe integer")
      }
      count
    }
    _ => raise Invalid(label + " must be a non-negative safe integer")
  }
}

///|
/// Require a safe integer without the JSON-unstable negative zero. Times are
/// signed, so the lower bound is the `Int` minimum.
/// Source: `json.ts:44` `sessionFormatSafeInteger`.
fn session_format_safe_integer(
  value : Json,
  label : String,
) -> Int raise SessionFormatError {
  match value {
    Number(number, ..) => {
      if number.is_nan() || number.is_inf() {
        raise Invalid(label + " must be a safe integer")
      }
      if number == 0.0 && 1.0 / number < 0.0 {
        raise Invalid(label + " must be a safe integer")
      }
      if number < -2147483648.0 || number > 2147483647.0 {
        raise Invalid(label + " must be a safe integer")
      }
      let integer = number.to_int()
      if integer.to_double() != number {
        raise Invalid(label + " must be a safe integer")
      }
      integer
    }
    _ => raise Invalid(label + " must be a safe integer")
  }
}

///|
/// Require a string member.
/// Source: the `typeof value !== 'string'` branches throughout `codec.ts`.
fn session_format_string(
  value : Json,
  label : String,
) -> String raise SessionFormatError {
  match value {
    String(text) => text
    _ => raise Invalid(label + " must be a string")
  }
}

///|
/// Require a JSON object at the durable input boundary.
/// Source: `codec.ts:264` `jsonRecord`.
fn json_record(
  value : Json,
  label : String,
) -> Map[String, Json] raise SessionFormatError {
  match value {
    Object(entries) => entries
    _ => raise Invalid(label + " must be an object")
  }
}

///|
/// Reject missing and unaudited members.
/// Source: `codec.ts:276` `exactKeys`.
fn exact_keys(
  record : Map[String, Json],
  required : Array[String],
  optional : Array[String],
  label : String,
) -> Unit raise SessionFormatError {
  for key in required {
    if !record.contains(key) {
      raise Invalid(label + " lacks " + key)
    }
  }
  for key, _ in record {
    if !required.contains(key) && !optional.contains(key) {
      raise Invalid(label + " has unexpected field " + key)
    }
  }
}

///|
/// Detach and validate a caller-supplied lossless JSON value.
/// Source: `json.ts:71` `snapshotSessionFormatJson`.
fn snapshot_session_format_json(
  value : Json,
  label : String,
) -> Json raise SessionFormatError {
  match @util.snapshot_json_value(value) {
    Some(snapshot) => snapshot
    None => raise Invalid(label + " is not lossless JSON")
  }
}
