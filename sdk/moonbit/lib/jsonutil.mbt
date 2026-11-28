// JSON + URL helpers shared by the client, the mock transport and the
// conformance runner.

///|
/// `Json` object payload, or None for non-object values.
pub fn json_object(value : Json) -> Map[String, Json]? {
  match value {
    Object(fields) => Some(fields)
    _ => None
  }
}

///|
/// First-class string payload ("" when the value is not a string).
pub fn json_string(value : Json) -> String {
  match value {
    String(text) => text
    _ => ""
  }
}

///|
/// Object member as string ("" when missing or not a string).
pub fn json_string_field(fields : Map[String, Json], key : String) -> String {
  match fields.get(key) {
    Some(String(text)) => text
    _ => ""
  }
}

///|
/// Object member as number (None when missing or not a number).
pub fn json_number_field(
  fields : Map[String, Json],
  key : String,
) -> Double? {
  match fields.get(key) {
    Some(Number(n, ..)) => Some(n)
    _ => None
  }
}

///|
/// Object member as bool (None when missing or not a bool).
pub fn json_bool_field(fields : Map[String, Json], key : String) -> Bool? {
  match fields.get(key) {
    Some(True) => Some(true)
    Some(False) => Some(false)
    _ => None
  }
}

///|
/// Percent-encode like JavaScript's encodeURIComponent (CONTRACT.md §2):
/// UTF-8 bytes, unreserved set kept literal, uppercase hex escapes.
pub fn percent_encode(text : String) -> String {
  let data = @utf8.encode(text)
  let buf = StringBuilder::new()
  for i in 0..<data.length() {
    let byte = data[i].to_int()
    if byte_is_unreserved(byte) {
      buf.write_char(Char::from_int(byte))
    } else {
      buf.write_char('%')
      buf.write_char(hex_digit(byte >> 4))
      buf.write_char(hex_digit(byte))
    }
  }
  buf.to_string()
}

///|
fn byte_is_unreserved(byte : Int) -> Bool {
  if byte >= 65 && byte <= 90 {
    return true // A-Z
  }
  if byte >= 97 && byte <= 122 {
    return true // a-z
  }
  if byte >= 48 && byte <= 57 {
    return true // 0-9
  }
  match byte {
    45 | 95 | 46 | 126 | 33 | 42 | 39 | 40 | 41 => true // - _ . ~ ! * ' ( )
    _ => false
  }
}

///|
fn hex_digit(nibble : Int) -> Char {
  let v = nibble & 0xF
  if v < 10 {
    Char::from_int(v + 48) // '0'..'9'
  } else {
    Char::from_int(v - 10 + 65) // 'A'..'F'
  }
}

///|
/// Build `?k=v&…` from key/value pairs, skipping None values.
pub fn query_string(query : Array[(String, String?)]) -> String {
  let buf = StringBuilder::new()
  let mut first = true
  for pair in query {
    let (key, value) = pair
    match value {
      None => continue
      Some(text) => {
        if first {
          buf.write_char('?')
          first = false
        } else {
          buf.write_char('&')
        }
        buf.write_string(percent_encode(key))
        buf.write_char('=')
        buf.write_string(percent_encode(text))
      }
    }
  }
  buf.to_string()
}

///|
/// The path part of a URL: everything after the host, up to `?`.
pub fn url_path(url : String) -> String {
  let buf = StringBuilder::new()
  for ch in url {
    if ch == '?' {
      break
    }
    buf.write_char(ch)
  }
  let without_query = buf.to_string()
  let chars = without_query.to_array()
  let n = chars.length()
  let mut i = 0
  while i < n {
    if chars[i] == '/' && i + 1 < n && chars[i + 1] == '/' {
      let mut j = i + 2
      while j < n && chars[j] != '/' {
        j += 1
      }
      let out = StringBuilder::new()
      while j < n {
        out.write_char(chars[j])
        j += 1
      }
      return out.to_string()
    }
    i += 1
  }
  without_query
}

///|
/// The standard service envelope (CONTRACT.md §1): success → the unwrapped
/// `data`; `ok:false` or non-2xx → `HarnessError` with status + code.
pub fn parse_envelope(reply : HttpReply) -> Json raise HarnessError {
  let text = @utf8.decode_lossy(reply.body)
  let value = @json.parse(text) catch { _ => Json::null() }
  let error_code = match json_object(value) {
    Some(fields) =>
      match fields.get("error") {
        Some(String(text)) => Some(text)
        _ => None
      }
    None => None
  }
  let is_error_status = reply.status < 200 || reply.status >= 300
  if is_error_status {
    raise HarnessError(HarnessFailure::{
      message: error_code.unwrap_or("http \{reply.status}"),
      status: Some(reply.status),
      code: error_code,
    })
  }
  let ok = match json_object(value) {
    Some(fields) =>
      match fields.get("ok") {
        Some(True) => true
        _ => false
      }
    None => false
  }
  if !ok {
    raise HarnessError(HarnessFailure::{
      message: error_code.unwrap_or("missing envelope"),
      status: Some(reply.status),
      code: error_code,
    })
  }
  match json_object(value) {
    Some(fields) => fields.get("data").unwrap_or(Json::null())
    None => Json::null()
  }
}

///|
/// Raw-bytes variant of the envelope walk (CONTRACT.md §1 `getAttachment`):
/// non-2xx → "http <status>" without the envelope fallback.
pub fn parse_bytes_reply(reply : HttpReply) -> Bytes raise HarnessError {
  if reply.status < 200 || reply.status >= 300 {
    raise HarnessError(HarnessFailure::{
      message: "http \{reply.status}",
      status: Some(reply.status),
      code: None,
    })
  }
  reply.body
}
