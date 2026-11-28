// HarnessClient — the MoonBit interface adapter for the harness host service
// (sdk/CONTRACT.md §2). Thin, faithful HTTP client: every method maps one
// service route; payloads stay JSON-native.

///|
pub(all) struct HarnessClient[T] {
  transport : T
  base_url : String
  timeout_ms : Int
}

///|
/// `base_url` like "http://127.0.0.1:31080"; trailing slashes stripped.
pub fn[T : Transport] HarnessClient::new(
  base_url : String,
  transport : T,
) -> HarnessClient[T] {
  let buf = StringBuilder::new()
  let chars = base_url.to_array()
  let mut end = chars.length()
  while end > 0 && chars[end - 1] == '/' {
    end -= 1
  }
  for i in 0..<end {
    buf.write_char(chars[i])
  }
  { transport, base_url: buf.to_string(), timeout_ms: 120000 }
}

///|
fn[T : Transport] HarnessClient::build_url(
  self : HarnessClient[T],
  path : String,
  query : Array[(String, String?)],
) -> String {
  self.base_url + path + query_string(query)
}

///|
/// Text (JSON envelope) request: success → the unwrapped `data`.
fn[T : Transport] HarnessClient::request_json(
  self : HarnessClient[T],
  http_method : String,
  path : String,
  query : Array[(String, String?)],
  body~ : Json? = None,
) -> Json raise HarnessError {
  let payload = match body {
    Some(value) => @utf8.encode(Json::stringify(value))
    None => b""
  }
  let reply = self.transport.request(http_method, self.build_url(path, query), payload)
  parse_envelope(reply)
}

///|
/// Raw request for the binary routes (upload / attachment read-back).
fn[T : Transport] HarnessClient::request_raw(
  self : HarnessClient[T],
  http_method : String,
  path : String,
  query : Array[(String, String?)],
  body : Bytes,
) -> HttpReply raise HarnessError {
  self.transport.request(http_method, self.build_url(path, query), body)
}

///|
fn[T : Transport] HarnessClient::session_path(
  self : HarnessClient[T],
  session_id : String,
  suffix : String,
) -> String {
  "/api/sessions/\{percent_encode(session_id)}\{suffix}"
}

///|
/// Optional string → JSON string member, omitted when None.
fn json_put_string(
  fields : Map[String, Json],
  key : String,
  value : String?,
) -> Unit {
  match value {
    Some(text) => fields[key] = Json::string(text)
    None => ()
  }
}

///|
// --- system -------------------------------------------------------------------

///|
/// `GET /healthz` — returns the unwrapped status fields (`initialized`,
/// `sessions`, `provider`, `model`, …); 503 raises ("worker not ready").
pub fn[T : Transport] HarnessClient::health(self : HarnessClient[T]) -> Json raise HarnessError {
  self.request_json("GET", "/healthz", [], body=None)
}

///|
pub fn[T : Transport] HarnessClient::status(self : HarnessClient[T]) -> Json raise HarnessError {
  self.request_json("GET", "/api/status", [], body=None)
}

///|
pub fn[T : Transport] HarnessClient::set_policy(self : HarnessClient[T], policy : String) -> Json raise HarnessError {
  self.request_json("PUT", "/api/policy", [], body=Some(Json::object({ "policy": Json::string(policy) })))
}

///|
/// `POST /api/decisions/:id` — the decision payload (`{"action":…}` or
/// `{"answers":[…]}`); 410 when the id is stale.
pub fn[T : Transport] HarnessClient::answer_decision(
  self : HarnessClient[T],
  id : String,
  payload : Json,
) -> Json raise HarnessError {
  self.request_json(
    "POST",
    "/api/decisions/\{percent_encode(id)}",
    [],
    body=Some(payload),
  )
}

///|
pub fn[T : Transport] HarnessClient::restart_service(self : HarnessClient[T]) -> Json raise HarnessError {
  self.request_json("POST", "/api/service/restart", [], body=None)
}

///|
pub fn[T : Transport] HarnessClient::get_config(self : HarnessClient[T]) -> Json raise HarnessError {
  self.request_json("GET", "/api/config", [], body=None)
}

///|
pub fn[T : Transport] HarnessClient::update_config(self : HarnessClient[T], patch : Json) -> Json raise HarnessError {
  self.request_json("PUT", "/api/config", [], body=Some(patch))
}

///|
// --- sessions -------------------------------------------------------------------

///|
pub fn[T : Transport] HarnessClient::list_sessions(self : HarnessClient[T]) -> Json raise HarnessError {
  self.request_json("GET", "/api/sessions", [], body=None)
}

///|
pub fn[T : Transport] HarnessClient::create_session(
  self : HarnessClient[T],
  cwd~ : String = "",
) -> Json raise HarnessError {
  self.request_json(
    "POST",
    "/api/sessions",
    [],
    body=Some(Json::object({ "cwd": Json::string(cwd) })),
  )
}

///|
pub fn[T : Transport] HarnessClient::get_session_events(
  self : HarnessClient[T],
  session_id : String,
) -> Json raise HarnessError {
  self.request_json("GET", self.session_path(session_id, "/events"), [], body=None)
}

///|
pub fn[T : Transport] HarnessClient::send_message(
  self : HarnessClient[T],
  session_id : String,
  text : String,
) -> Json raise HarnessError {
  self.request_json(
    "POST",
    self.session_path(session_id, "/messages"),
    [],
    body=Some(Json::object({ "text": Json::string(text) })),
  )
}

///|
/// `parts` admit `{"type":"text","text":…}` and
/// `{"type":"image"|"file","receiptId":…}`.
pub fn[T : Transport] HarnessClient::send_message_parts(
  self : HarnessClient[T],
  session_id : String,
  text : String,
  parts : Json,
) -> Json raise HarnessError {
  self.request_json(
    "POST",
    self.session_path(session_id, "/messages"),
    [],
    body=Some(Json::object({ "text": Json::string(text), "parts": parts })),
  )
}

///|
pub fn[T : Transport] HarnessClient::rename_session(
  self : HarnessClient[T],
  session_id : String,
  title : String,
) -> Json raise HarnessError {
  self.request_json(
    "POST",
    self.session_path(session_id, "/rename"),
    [],
    body=Some(Json::object({ "title": Json::string(title) })),
  )
}

///|
pub fn[T : Transport] HarnessClient::compact_session(self : HarnessClient[T], session_id : String) -> Json raise HarnessError {
  self.request_json("POST", self.session_path(session_id, "/compact"), [], body=None)
}

///|
/// `at_seq` omitted (null) forks through the latest completed turn.
pub fn[T : Transport] HarnessClient::fork_session(
  self : HarnessClient[T],
  session_id : String,
  at_seq~ : Int? = None,
) -> Json raise HarnessError {
  let body = match at_seq {
    Some(seq) => Json::object({ "atSeq": Json::number(seq.to_double()) })
    None => Json::object({})
  }
  self.request_json("POST", self.session_path(session_id, "/fork"), [], body=Some(body))
}

///|
/// The presentation is a per-session composition choice: re-declaring a
/// different mode on the same session refuses — toggle on a fresh session.
pub fn[T : Transport] HarnessClient::set_tool_mode(
  self : HarnessClient[T],
  session_id : String,
  mode : String,
) -> Json raise HarnessError {
  self.request_json(
    "POST",
    self.session_path(session_id, "/tool-mode"),
    [],
    body=Some(Json::object({ "mode": Json::string(mode) })),
  )
}

///|
pub fn[T : Transport] HarnessClient::cancel_session(self : HarnessClient[T], session_id : String) -> Json raise HarnessError {
  self.request_json(
    "POST",
    self.session_path(session_id, "/cancel"),
    [],
    body=Some(Json::object({})),
  )
}

///|
pub fn[T : Transport] HarnessClient::delete_session(self : HarnessClient[T], session_id : String) -> Json raise HarnessError {
  self.request_json("DELETE", self.session_path(session_id, ""), [], body=None)
}

///|
/// `op` ∈ `archive|unarchive|pin|unpin`.
pub fn[T : Transport] HarnessClient::session_ledger_op(
  self : HarnessClient[T],
  session_id : String,
  op : String,
) -> Json raise HarnessError {
  self.request_json("POST", self.session_path(session_id, "/\{op}"), [], body=None)
}

///|
// --- uploads & references ---------------------------------------------------------

///|
/// Raw octet-stream upload; with `media_type` the bytes stage as an image,
/// without it they store verbatim as a file. Returns `{receiptId, attachment}`.
pub fn[T : Transport] HarnessClient::upload_file(
  self : HarnessClient[T],
  data : Bytes,
  name : String,
  session_id~ : String? = None,
  media_type~ : String? = None,
) -> Json raise HarnessError {
  let reply = self.request_raw(
    "POST",
    "/api/session/uploadFileBinary",
    [
      ("name", Some(name)),
      ("sessionId", session_id),
      ("mediaType", media_type),
    ],
    data,
  )
  parse_envelope(reply)
}

///|
pub fn[T : Transport] HarnessClient::get_attachment(self : HarnessClient[T], attachment_id : String) -> Bytes raise HarnessError {
  let reply = self.request_raw(
    "GET",
    "/api/attachments/\{percent_encode(attachment_id)}",
    [],
    b"",
  )
  parse_bytes_reply(reply)
}

///|
pub fn[T : Transport] HarnessClient::list_references(
  self : HarnessClient[T],
  session_id~ : String? = None,
  query~ : String = "",
) -> Json raise HarnessError {
  self.request_json("GET", "/api/references", [("sessionId", session_id), ("q", Some(query))], body=None)
}

///|
// --- skills -------------------------------------------------------------------

///|
pub fn[T : Transport] HarnessClient::list_skills(self : HarnessClient[T], session_id~ : String? = None) -> Json raise HarnessError {
  self.request_json("GET", "/api/skills", [("sessionId", session_id)], body=None)
}

///|
pub fn[T : Transport] HarnessClient::list_managed_skills(self : HarnessClient[T]) -> Json raise HarnessError {
  self.request_json("GET", "/api/skills/manage", [], body=None)
}

///|
pub fn[T : Transport] HarnessClient::create_skill(self : HarnessClient[T], draft : Json) -> Json raise HarnessError {
  self.request_json("POST", "/api/skills/manage", [], body=Some(draft))
}

///|
pub fn[T : Transport] HarnessClient::import_skill(self : HarnessClient[T], path : String) -> Json raise HarnessError {
  self.request_json(
    "POST",
    "/api/skills/manage/import",
    [],
    body=Some(Json::object({ "path": Json::string(path) })),
  )
}

///|
pub fn[T : Transport] HarnessClient::delete_skill(self : HarnessClient[T], name : String) -> Json raise HarnessError {
  self.request_json("DELETE", "/api/skills/manage/\{percent_encode(name)}", [], body=None)
}

///|
// --- workspaces -------------------------------------------------------------------

///|
pub fn[T : Transport] HarnessClient::list_workspaces(self : HarnessClient[T]) -> Json raise HarnessError {
  self.request_json("GET", "/api/workspaces", [], body=None)
}

///|
pub fn[T : Transport] HarnessClient::create_workspace(self : HarnessClient[T], path : String) -> Json raise HarnessError {
  self.request_json(
    "POST",
    "/api/workspaces",
    [],
    body=Some(Json::object({ "path": Json::string(path) })),
  )
}

///|
pub fn[T : Transport] HarnessClient::initialize_default_workspaces(self : HarnessClient[T]) -> Json raise HarnessError {
  self.request_json("POST", "/api/workspaces/initialize-default", [], body=None)
}

///|
pub fn[T : Transport] HarnessClient::reorder_workspace(
  self : HarnessClient[T],
  id : String,
  before_id~ : String? = None,
) -> Json raise HarnessError {
  let fields : Map[String, Json] = {}
  fields["id"] = Json::string(id)
  match before_id {
    Some(text) => fields["beforeId"] = Json::string(text)
    None => ()
  }
  self.request_json("POST", "/api/workspaces/reorder", [], body=Some(Json::object(fields)))
}

///|
pub fn[T : Transport] HarnessClient::rename_workspace(
  self : HarnessClient[T],
  id : String,
  title : String,
) -> Json raise HarnessError {
  self.request_json(
    "POST",
    "/api/workspaces/\{percent_encode(id)}/rename",
    [],
    body=Some(Json::object({ "title": Json::string(title) })),
  )
}

///|
pub fn[T : Transport] HarnessClient::insert_session_before(
  self : HarnessClient[T],
  workspace_id : String,
  session_id : String,
  before_session_id~ : String? = None,
) -> Json raise HarnessError {
  let fields : Map[String, Json] = {}
  fields["sessionId"] = Json::string(session_id)
  match before_session_id {
    Some(text) => fields["beforeSessionId"] = Json::string(text)
    None => ()
  }
  self.request_json(
    "POST",
    "/api/workspaces/\{percent_encode(workspace_id)}/insert-session",
    [],
    body=Some(Json::object(fields)),
  )
}

///|
pub fn[T : Transport] HarnessClient::delete_workspace(self : HarnessClient[T], id : String) -> Json raise HarnessError {
  self.request_json("DELETE", "/api/workspaces/\{percent_encode(id)}", [], body=None)
}

///|
// --- plugins & install jobs ---------------------------------------------------------

///|
pub fn[T : Transport] HarnessClient::list_plugins(self : HarnessClient[T], language~ : String? = None) -> Json raise HarnessError {
  self.request_json("GET", "/api/plugins", [("language", language)], body=None)
}

///|
pub fn[T : Transport] HarnessClient::install_plugin(
  self : HarnessClient[T],
  spec : String,
  enabled~ : Bool? = None,
  request_id~ : String? = None,
) -> Json raise HarnessError {
  let fields : Map[String, Json] = {}
  fields["spec"] = Json::string(spec)
  match enabled {
    Some(flag) => fields["enabled"] = Json::boolean(flag)
    None => ()
  }
  json_put_string(fields, "requestId", request_id)
  self.request_json("POST", "/api/plugins/install", [], body=Some(Json::object(fields)))
}

///|
pub fn[T : Transport] HarnessClient::install_status(self : HarnessClient[T], request_id : String) -> Json raise HarnessError {
  self.request_json("GET", "/api/plugins/install/\{percent_encode(request_id)}", [], body=None)
}

///|
pub fn[T : Transport] HarnessClient::cancel_install(self : HarnessClient[T], request_id : String) -> Json raise HarnessError {
  self.request_json(
    "POST",
    "/api/plugins/install/cancel",
    [],
    body=Some(Json::object({ "requestId": Json::string(request_id) })),
  )
}

///|
pub fn[T : Transport] HarnessClient::inspect_plugin(self : HarnessClient[T], spec : String) -> Json raise HarnessError {
  self.request_json(
    "POST",
    "/api/plugins/install/inspect",
    [],
    body=Some(Json::object({ "spec": Json::string(spec) })),
  )
}

///|
pub fn[T : Transport] HarnessClient::list_plugin_versions(self : HarnessClient[T], name : String) -> Json raise HarnessError {
  let data = self.request_json("GET", "/api/plugins/versions", [("name", Some(name))], body=None)
  match json_object(data) {
    Some(fields) =>
      match fields.get("versions") {
        Some(versions) => versions
        None => Json::array([])
      }
    None => Json::array([])
  }
}

///|
pub fn[T : Transport] HarnessClient::set_plugin_enabled(
  self : HarnessClient[T],
  name : String,
  enabled : Bool,
) -> Json raise HarnessError {
  let verb = if enabled { "enable" } else { "disable" }
  self.request_json("POST", "/api/plugins/\{percent_encode(name)}/\{verb}", [], body=None)
}

///|
pub fn[T : Transport] HarnessClient::set_plugin_entry_enabled(
  self : HarnessClient[T],
  name : String,
  entry_id : String,
  enabled : Bool,
) -> Json raise HarnessError {
  let verb = if enabled { "enable" } else { "disable" }
  self.request_json(
    "POST",
    "/api/plugins/\{percent_encode(name)}/entries/\{percent_encode(entry_id)}/\{verb}",
    [],
    body=None,
  )
}

///|
pub fn[T : Transport] HarnessClient::plugin_detail(
  self : HarnessClient[T],
  name : String,
  language~ : String? = None,
) -> Json raise HarnessError {
  self.request_json(
    "GET",
    "/api/plugins/\{percent_encode(name)}/detail",
    [("language", language)],
    body=None,
  )
}

///|
pub fn[T : Transport] HarnessClient::update_plugin(
  self : HarnessClient[T],
  name : String,
  version~ : String? = None,
) -> Json raise HarnessError {
  let fields : Map[String, Json] = {}
  match version {
    Some(text) => fields["version"] = Json::string(text)
    None => ()
  }
  self.request_json("POST", "/api/plugins/\{percent_encode(name)}/update", [], body=Some(Json::object(fields)))
}

///|
pub fn[T : Transport] HarnessClient::remove_plugin(self : HarnessClient[T], name : String) -> Json raise HarnessError {
  self.request_json("DELETE", "/api/plugins/\{percent_encode(name)}", [], body=None)
}

///|
// --- mcp ------------------------------------------------------------------------

///|
pub fn[T : Transport] HarnessClient::list_mcp_servers(self : HarnessClient[T]) -> Json raise HarnessError {
  self.request_json("GET", "/api/mcp", [], body=None)
}

///|
pub fn[T : Transport] HarnessClient::add_mcp_server(self : HarnessClient[T], server : Json) -> Json raise HarnessError {
  self.request_json("POST", "/api/mcp", [], body=Some(server))
}

///|
pub fn[T : Transport] HarnessClient::reconnect_mcp_server(self : HarnessClient[T], name : String) -> Json raise HarnessError {
  self.request_json("POST", "/api/mcp/\{percent_encode(name)}/reconnect", [], body=None)
}

///|
pub fn[T : Transport] HarnessClient::remove_mcp_server(self : HarnessClient[T], name : String) -> Json raise HarnessError {
  self.request_json("DELETE", "/api/mcp/\{percent_encode(name)}", [], body=None)
}

///|
// --- plugin market ----------------------------------------------------------------

///|
pub fn[T : Transport] HarnessClient::list_market_indexes(self : HarnessClient[T], language~ : String? = None) -> Json raise HarnessError {
  self.request_json("GET", "/api/plugin-market/indexes", [("language", language)], body=None)
}

///|
pub fn[T : Transport] HarnessClient::set_market_indexes(self : HarnessClient[T], urls : Array[String]) -> Json raise HarnessError {
  let items = []
  for url in urls {
    items.push(Json::string(url))
  }
  self.request_json(
    "POST",
    "/api/plugin-market/indexes",
    [],
    body=Some(Json::object({ "urls": Json::array(items) })),
  )
}

///|
pub fn[T : Transport] HarnessClient::search_market(
  self : HarnessClient[T],
  url : String,
  query : String,
  language~ : String? = None,
) -> Json raise HarnessError {
  let fields : Map[String, Json] = {}
  fields["url"] = Json::string(url)
  fields["query"] = Json::string(query)
  match language {
    Some(text) => fields["language"] = Json::string(text)
    None => ()
  }
  self.request_json("POST", "/api/plugin-market/search", [], body=Some(Json::object(fields)))
}

///|
pub fn[T : Transport] HarnessClient::market_entry_detail(
  self : HarnessClient[T],
  url : String,
  name : String,
  version~ : String? = None,
  language~ : String? = None,
) -> Json raise HarnessError {
  self.request_json(
    "GET",
    "/api/plugin-market/detail",
    [("url", Some(url)), ("name", Some(name)), ("version", version), ("language", language)],
    body=None,
  )
}

///|
// --- providers & endpoint probe -----------------------------------------------------

///|
pub fn[T : Transport] HarnessClient::list_providers(self : HarnessClient[T]) -> Json raise HarnessError {
  self.request_json("GET", "/api/providers", [], body=None)
}

///|
pub fn[T : Transport] HarnessClient::update_providers(self : HarnessClient[T], ops : Json) -> Json raise HarnessError {
  self.request_json("PUT", "/api/providers", [], body=Some(Json::object({ "ops": ops })))
}

///|
pub fn[T : Transport] HarnessClient::activate_provider(
  self : HarnessClient[T],
  route : String,
  model~ : String? = None,
) -> Json raise HarnessError {
  let fields : Map[String, Json] = {}
  fields["route"] = Json::string(route)
  match model {
    Some(text) => fields["model"] = Json::string(text)
    None => ()
  }
  self.request_json("POST", "/api/providers/activate", [], body=Some(Json::object(fields)))
}

///|
/// Probe accepts `{baseURL?, apiKey?, route?, headers?}`; `headers` rides the
/// query JSON-stringified.
pub fn[T : Transport] HarnessClient::endpoint_models(self : HarnessClient[T], probe : Json) -> Json raise HarnessError {
  let fields = match json_object(probe) {
    Some(fields) => fields
    None => {
      let empty : Map[String, Json] = {}
      empty
    }
  }
  fn string_param(key : String) -> String? {
    match fields.get(key) {
      Some(String(text)) => Some(text)
      _ => None
    }
  }
  let headers_query = match fields.get("headers") {
    Some(headers) => Some(Json::stringify(headers))
    None => None
  }
  self.request_json(
    "GET",
    "/api/endpoint/models",
    [
      ("baseURL", string_param("baseURL")),
      ("apiKey", string_param("apiKey")),
      ("route", string_param("route")),
      ("headers", headers_query),
    ],
    body=None,
  )
}
