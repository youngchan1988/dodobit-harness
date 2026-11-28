// In-memory fake transport for unit tests: canned route replies plus a
// request log (mirrors the in-process mock servers of the other adapters).

///|
pub struct MockTransport {
  routes : Array[(String, String, Int, Json)]
  byte_routes : Array[(String, String, Int, Bytes)]
  requests : Array[RecordedRequest]
}

///|
pub(all) struct RecordedRequest {
  http_method : String
  url : String
  body : Bytes
}

///|
pub fn MockTransport::new() -> MockTransport {
  { routes: [], byte_routes: [], requests: [] }
}

///|
/// Register a canned raw-bytes reply (attachment read-back).
pub fn MockTransport::route_bytes(
  self : MockTransport,
  http_method : String,
  path : String,
  status~ : Int = 200,
  body~ : Bytes,
) -> Unit {
  self.byte_routes.push((http_method, path, status, body))
}

///|
/// Register a canned reply for `http_method path` (exact path match, query
/// ignored).
pub fn MockTransport::route(
  self : MockTransport,
  http_method : String,
  path : String,
  status~ : Int = 200,
  envelope~ : Json,
) -> Unit {
  self.routes.push((http_method, path, status, envelope))
}

///|
pub fn MockTransport::last_request(self : MockTransport) -> RecordedRequest? {
  match self.requests.length() {
    0 => None
    n => Some(self.requests[n - 1])
  }
}

///|
/// The recorded request body decoded as UTF-8 text.
pub fn RecordedRequest::body_text(self : RecordedRequest) -> String {
  @utf8.decode_lossy(self.body)
}

///|
pub impl Transport for MockTransport with fn request(self, http_method : String, url : String, body : Bytes) -> HttpReply raise HarnessError {
  self.requests.push({ http_method, url, body })
  let path = url_path(url)
  for route in self.byte_routes {
    let (route_method, route_path, route_status, route_body) = route
    if route_method == http_method && route_path == path {
      return { status: route_status, body: route_body }
    }
  }
  for route in self.routes {
    let (route_method, route_path, route_status, route_envelope) = route
    if route_method == http_method && route_path == path {
      return {
        status: route_status,
        body: @utf8.encode(Json::stringify(route_envelope)),
      }
    }
  }
  {
    status: 404,
    body: @utf8.encode(
      Json::stringify(
        Json::object({
          "ok": Json::boolean(false),
          "error": Json::string("no route: \{http_method} \{path}"),
        }),
      ),
    ),
  }
}
