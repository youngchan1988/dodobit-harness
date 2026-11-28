// Transport seam (sdk/CONTRACT.md §1). The client stays target-agnostic:
// `nodejs/` binds it to Node over the glue bridge, unit tests use
// MockTransport.

///|
/// One HTTP reply at the transport layer: raw bytes plus status.
pub(all) struct HttpReply {
  status : Int
  body : Bytes
}

///|
pub(open) trait Transport {
  fn request(
    Self,
    http_method : String,
    url : String,
    body : Bytes,
  ) -> HttpReply raise HarnessError
}
