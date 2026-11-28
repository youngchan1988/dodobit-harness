// NodeTransport — the js-target Transport implementation over glue.cjs.

///|
pub struct NodeTransport {
  timeout_ms : Int
}

///|
pub fn NodeTransport::new(timeout_ms~ : Int = 120000) -> NodeTransport {
  { timeout_ms }
}

///|
pub impl @lib.Transport for NodeTransport with fn request(
  self,
  method : String,
  url : String,
  body : Bytes,
) -> @lib.HttpReply raise @lib.HarnessError {
  ignore(self)
  let body_base64 = if body.length() == 0 {
    ""
  } else {
    @base64.encode(body)
  }
  let reply_text = js_http_request(method, url, body_base64)
  let value = @json.parse(reply_text) catch {
    _ => raise @lib.HarnessError::transport("bridge returned an unparsable reply")
  }
  match value {
    Object(fields) => {
      let status = match fields.get("status") {
        Some(Number(n, ..)) => n.to_int()
        _ => 0
      }
      if status == 0 {
        let error = match fields.get("error") {
          Some(String(text)) => text
          _ => "bridge transport failure"
        }
        raise @lib.HarnessError::transport(error)
      }
      let body = match fields.get("base64") {
        Some(String(encoded)) =>
          @base64.decode(encoded) catch {
            _ => raise @lib.HarnessError::transport("bridge body was not valid base64")
          }
        _ => b""
      }
      @lib.HttpReply::{ status, body }
    }
    _ => raise @lib.HarnessError::transport("bridge returned an unparsable reply")
  }
}
