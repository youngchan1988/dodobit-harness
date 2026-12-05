// A JSON serializer that keeps non-ASCII characters as raw UTF-8.
// `Json::stringify` escapes them (\uXXXX), which is wire-correct but breaks
// the SDK conformance's raw-text assertions (e.g. a workspace title in a
// response body). Only required escapes are emitted; everything else rides
// as UTF-8, matching JavaScript's JSON.stringify.

///|
pub fn json_to_wire(value : Json) -> String {
  let out : StringBuilder = StringBuilder::new()
  write_json(out, value)
  out.to_string()
}

///|
fn write_json(out : StringBuilder, value : Json) -> Unit {
  match value {
    Null => out.write_string("null")
    True => out.write_string("true")
    False => out.write_string("false")
    Number(n, ..) => out.write_string(json_number_text(n))
    String(text) => write_json_string(out, text)
    Array(items) => {
      out.write_string("[")
      for i, item in items {
        if i > 0 {
          out.write_string(",")
        }
        write_json(out, item)
      }
      out.write_string("]")
    }
    Object(entries) => {
      out.write_string("{")
      let mut first = true
      for key, item in entries {
        if !first {
          out.write_string(",")
        }
        first = false
        write_json_string(out, key)
        out.write_string(":")
        write_json(out, item)
      }
      out.write_string("}")
    }
  }
}

///|
/// Numbers: integers without a decimal point, doubles in shortest form.
fn json_number_text(n : Double) -> String {
  let as_int = n.to_int64()
  if as_int.to_double() == n && n.abs() < 9.0e15 {
    "\{as_int}"
  } else {
    "\{n}"
  }
}

///|
fn write_json_string(out : StringBuilder, text : String) -> Unit {
  out.write_string("\"")
  for ch in text {
    match ch {
      '"' => out.write_string("\\\"")
      '\\' => out.write_string("\\\\")
      '\n' => out.write_string("\\n")
      '\r' => out.write_string("\\r")
      '\t' => out.write_string("\\t")
      '\b' => out.write_string("\\b")
      '\u{0C}' => out.write_string("\\f")
      c =>
        if c < ' ' {
          out.write_string("\\u\{code_hex(c)}")
        } else {
          out.write_char(c)
        }
    }
  }
  out.write_string("\"")
}

///|
fn code_hex(c : Char) -> String {
  let code = c.to_int()
  let digits = "0123456789abcdef"
  fn hex2(v : Int) -> String {
    let view = digits.clamped_view()
    let hi = Char::from_int(view.unsafe_charcode_at((v >> 4) & 0xF))
    let lo = Char::from_int(view.unsafe_charcode_at(v & 0xF))
    "\{hi}\{lo}"
  }
  "\{hex2((code >> 8) & 0xFF)}\{hex2(code & 0xFF)}"
}
