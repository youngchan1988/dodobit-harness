// Adapter unit tests: envelope handling, error mapping, and per-method HTTP
// shapes against MockTransport (sdk/CONTRACT.md §1–2).

///|
/// Run `body`, expecting a HarnessError; abort the test when it succeeds.
fn[T] expect_error(body : () -> T raise HarnessError) -> HarnessFailure {
  let _ = body() catch { HarnessError(failure) => return failure }
  abort("expected the call to fail")
}

///|
test "health returns data and surfaces the 503 not-ready refusal" {
  let transport = MockTransport::new()
  transport.route(
    "GET",
    "/healthz",
    envelope={ "ok": true, "data": { "initialized": true, "uptime_s": 3, "mode": "mock" } },
  )
  let client = HarnessClient::new("http://127.0.0.1:1/", transport)
  let health = client.health()
  assert_eq(json_string_field(json_object(health).unwrap(), "mode"), "mock")
  let not_ready = MockTransport::new()
  not_ready.route("GET", "/healthz", envelope={ "ok": false, "error": "harness worker not ready" }, status=503)
  let down_client = HarnessClient::new("http://127.0.0.1:1", not_ready)
  let error = expect_error(() => down_client.health())
  assert_eq(error.status, Some(503))
  assert_eq(error.code, Some("harness worker not ready"))
}

///|
test "ok:false with HTTP 200 maps to an adapter error carrying the code" {
  let transport = MockTransport::new()
  transport.route("GET", "/api/sessions", envelope={ "ok": false, "error": "session/unknown" })
  let client = HarnessClient::new("http://127.0.0.1:1", transport)
  let error = expect_error(() => client.list_sessions())
  assert_eq(error.status, Some(200))
  assert_eq(error.code, Some("session/unknown"))
}

///|
test "non-envelope 500 body falls back to the status line" {
  let transport = MockTransport::new()
  transport.route("GET", "/api/status", envelope={ "dead": "beef" }, status=500)
  let client = HarnessClient::new("http://127.0.0.1:1", transport)
  let error = expect_error(() => client.status())
  assert_eq(error.status, Some(500))
  assert_eq(error.message, "http 500")
}

///|
test "session methods hit their routes with the right bodies" {
  let transport = MockTransport::new()
  transport.route("GET", "/api/sessions", envelope={ "ok": true, "data": [{ "id": "s1" }] })
  transport.route("POST", "/api/sessions", envelope={ "ok": true, "data": { "sessionId": "s-new" } })
  transport.route("GET", "/api/sessions/a%20b%2Fc/events", envelope={ "ok": true, "data": [] })
  transport.route("POST", "/api/sessions/s1/messages", envelope={ "ok": true, "data": { "status": "completed" } })
  transport.route("POST", "/api/sessions/s1/rename", envelope={ "ok": true, "data": {} })
  transport.route("POST", "/api/sessions/s1/fork", envelope={ "ok": true, "data": { "sessionId": "s-child" } })
  transport.route("POST", "/api/sessions/s1/tool-mode", envelope={ "ok": true, "data": {} })
  transport.route("POST", "/api/sessions/s1/cancel", envelope={ "ok": true, "data": { "cancelling": true } })
  transport.route("POST", "/api/sessions/s1/pin", envelope={ "ok": true, "data": {} })
  transport.route("DELETE", "/api/sessions/s1", envelope={ "ok": true, "data": {} })
  let client = HarnessClient::new("http://127.0.0.1:1", transport)
  assert_eq(client.list_sessions(), Json::array([Json::object({ "id": Json::string("s1") })]))
  assert_eq(
    client.create_session(cwd="/tmp/w"),
    Json::object({ "sessionId": Json::string("s-new") }),
  )
  assert_eq(transport.last_request().unwrap().body_text(), "{\"cwd\":\"/tmp/w\"}")
  assert_eq(client.get_session_events("a b/c"), Json::array([]))
  assert_eq(transport.last_request().unwrap().url, "http://127.0.0.1:1/api/sessions/a%20b%2Fc/events")
  assert_eq(
    client.send_message("s1", "你好"),
    Json::object({ "status": Json::string("completed") }),
  )
  assert_eq(transport.last_request().unwrap().body_text(), "{\"text\":\"你好\"}")
  let _ = client.rename_session("s1", "标题")
  assert_eq(transport.last_request().unwrap().body_text(), "{\"title\":\"标题\"}")
  assert_eq(
    client.fork_session("s1"),
    Json::object({ "sessionId": Json::string("s-child") }),
  )
  assert_eq(transport.last_request().unwrap().body_text(), "{}")
  let _ = client.fork_session("s1", at_seq=Some(7))
  assert_eq(transport.last_request().unwrap().body_text(), "{\"atSeq\":7}")
  let _ = client.set_tool_mode("s1", "ptc")
  assert_eq(transport.last_request().unwrap().body_text(), "{\"mode\":\"ptc\"}")
  assert_eq(
    client.cancel_session("s1"),
    Json::object({ "cancelling": Json::boolean(true) }),
  )
  let _ = client.session_ledger_op("s1", "pin")
  assert_eq(transport.last_request().unwrap().url, "http://127.0.0.1:1/api/sessions/s1/pin")
  let _ = client.delete_session("s1")
  assert_eq(transport.last_request().unwrap().http_method, "DELETE")
}

///|
test "send_message_parts posts the resolved part list" {
  let transport = MockTransport::new()
  transport.route("POST", "/api/sessions/s1/messages", envelope={ "ok": true, "data": { "status": "completed" } })
  let client = HarnessClient::new("http://127.0.0.1:1", transport)
  let parts = Json::array([
    Json::object({ "type": Json::string("text"), "text": Json::string("看图") }),
    Json::object({ "type": Json::string("image"), "receiptId": Json::string("r1") }),
    Json::object({ "type": Json::string("file"), "receiptId": Json::string("r2") }),
  ])
  let _ = client.send_message_parts("s1", "看图", parts)
  assert_eq(
    transport.last_request().unwrap().body_text(),
    "{\"text\":\"看图\",\"parts\":[{\"type\":\"text\",\"text\":\"看图\"},{\"type\":\"image\",\"receiptId\":\"r1\"},{\"type\":\"file\",\"receiptId\":\"r2\"}]}",
  )
}

///|
test "upload_file posts raw bytes with query params and returns the receipt" {
  let transport = MockTransport::new()
  transport.route(
    "POST",
    "/api/session/uploadFileBinary",
    envelope={ "ok": true, "data": { "receiptId": "r9", "attachment": { "name": "notes.txt", "bytes": 20 } } },
  )
  let client = HarnessClient::new("http://127.0.0.1:1", transport)
  let receipt = client.upload_file(
    b"attachment file body",
    "notes.txt",
    session_id=Some("s1"),
    media_type=Some("text/plain"),
  )
  assert_eq(
    json_string_field(json_object(receipt).unwrap(), "receiptId"),
    "r9",
  )
  let request = transport.last_request().unwrap()
  assert_eq(request.url, "http://127.0.0.1:1/api/session/uploadFileBinary?name=notes.txt&sessionId=s1&mediaType=text%2Fplain")
  assert_eq(request.body_text(), "attachment file body")
}

///|
test "get_attachment returns the raw bytes and refuses 404" {
  let transport = MockTransport::new()
  let png = b"\x89PNG"
  transport.route_bytes("GET", "/api/attachments/a1", body=png)
  transport.route("GET", "/api/attachments/nope", envelope={ "ok": false, "error": "no such attachment" }, status=404)
  let client = HarnessClient::new("http://127.0.0.1:1", transport)
  let bytes = client.get_attachment("a1")
  assert_eq(bytes, png)
  let error = expect_error(() => client.get_attachment("nope"))
  assert_eq(error.status, Some(404))
}

///|
test "references and skills shape their queries and bodies" {
  let transport = MockTransport::new()
  transport.route("GET", "/api/references", envelope={ "ok": true, "data": [{ "path": "a.ts", "kind": "file" }] })
  transport.route("GET", "/api/skills", envelope={ "ok": true, "data": [] })
  transport.route("GET", "/api/skills/manage", envelope={ "ok": true, "data": { "roots": [], "skills": [] } })
  transport.route("POST", "/api/skills/manage", envelope={ "ok": true, "data": { "name": "greeter" } })
  transport.route("POST", "/api/skills/manage/import", envelope={ "ok": true, "data": {} })
  transport.route("DELETE", "/api/skills/manage/greeter", envelope={ "ok": true, "data": {} })
  let client = HarnessClient::new("http://127.0.0.1:1", transport)
  let _ = client.list_references(session_id=Some("s1"), query="nested")
  assert_eq(transport.last_request().unwrap().url, "http://127.0.0.1:1/api/references?sessionId=s1&q=nested")
  let _ = client.list_skills(session_id=Some("s2"))
  assert_eq(transport.last_request().unwrap().url, "http://127.0.0.1:1/api/skills?sessionId=s2")
  let _ = client.list_managed_skills()
  let _ = client.create_skill(
    Json::object({ "name": Json::string("greeter"), "description": Json::string("Says hello"), "body": Json::string("# Greeter") }),
  )
  assert_eq(
    transport.last_request().unwrap().body_text(),
    "{\"name\":\"greeter\",\"description\":\"Says hello\",\"body\":\"# Greeter\"}",
  )
  let _ = client.import_skill("/tmp/skill")
  assert_eq(transport.last_request().unwrap().body_text(), "{\"path\":\"/tmp/skill\"}")
  let _ = client.delete_skill("greeter")
  assert_eq(transport.last_request().unwrap().http_method, "DELETE")
}

///|
test "workspace methods cover create/rename/insert/reorder/delete" {
  let transport = MockTransport::new()
  transport.route("GET", "/api/workspaces", envelope={ "ok": true, "data": {} })
  transport.route("POST", "/api/workspaces", envelope={ "ok": true, "data": { "workspace": { "id": "w1" }, "created": true } })
  transport.route("POST", "/api/workspaces/initialize-default", envelope={ "ok": true, "data": { "created": false } })
  transport.route("POST", "/api/workspaces/reorder", envelope={ "ok": true, "data": {} })
  transport.route("POST", "/api/workspaces/w1/rename", envelope={ "ok": true, "data": {} })
  transport.route("POST", "/api/workspaces/w1/insert-session", envelope={ "ok": true, "data": {} })
  transport.route("DELETE", "/api/workspaces/w1", envelope={ "ok": true, "data": {} })
  let client = HarnessClient::new("http://127.0.0.1:1", transport)
  let _ = client.list_workspaces()
  let _ = client.create_workspace("/tmp/proj")
  assert_eq(transport.last_request().unwrap().body_text(), "{\"path\":\"/tmp/proj\"}")
  let _ = client.initialize_default_workspaces()
  let _ = client.reorder_workspace("w1", before_id=Some("w0"))
  assert_eq(transport.last_request().unwrap().body_text(), "{\"id\":\"w1\",\"beforeId\":\"w0\"}")
  let _ = client.reorder_workspace("w1")
  assert_eq(transport.last_request().unwrap().body_text(), "{\"id\":\"w1\"}")
  let _ = client.rename_workspace("w1", "项目")
  assert_eq(transport.last_request().unwrap().body_text(), "{\"title\":\"项目\"}")
  let _ = client.insert_session_before("w1", "s2", before_session_id=Some("s1"))
  assert_eq(transport.last_request().unwrap().body_text(), "{\"sessionId\":\"s2\",\"beforeSessionId\":\"s1\"}")
  let _ = client.insert_session_before("w1", "s2")
  assert_eq(transport.last_request().unwrap().body_text(), "{\"sessionId\":\"s2\"}")
  let _ = client.delete_workspace("w1")
  assert_eq(transport.last_request().unwrap().http_method, "DELETE")
}

///|
test "plugin surfaces: install job, toggles, detail, update, remove" {
  let transport = MockTransport::new()
  transport.route("GET", "/api/plugins", envelope={ "ok": true, "data": [] })
  transport.route("POST", "/api/plugins/install", envelope={ "ok": true, "data": { "requestId": "pi-1", "started": true } })
  transport.route("GET", "/api/plugins/install/pi-1", envelope={ "ok": true, "data": { "status": "done" } })
  transport.route("POST", "/api/plugins/install/cancel", envelope={ "ok": true, "data": { "status": "not-running" } })
  transport.route("POST", "/api/plugins/install/inspect", envelope={ "ok": true, "data": {} })
  transport.route("GET", "/api/plugins/versions", envelope={ "ok": true, "data": { "versions": ["1.0.0"] } })
  transport.route("POST", "/api/plugins/pack/enable", envelope={ "ok": true, "data": {} })
  transport.route("POST", "/api/plugins/pack/entries/e1/disable", envelope={ "ok": true, "data": {} })
  transport.route("GET", "/api/plugins/pack/detail", envelope={ "ok": true, "data": {} })
  transport.route("POST", "/api/plugins/pack/update", envelope={ "ok": true, "data": {} })
  transport.route("DELETE", "/api/plugins/pack", envelope={ "ok": true, "data": {} })
  let client = HarnessClient::new("http://127.0.0.1:1", transport)
  let _ = client.list_plugins(language=Some("go"))
  assert_eq(transport.last_request().unwrap().url, "http://127.0.0.1:1/api/plugins?language=go")
  assert_eq(
    client.install_plugin("npm:dodobit-time", enabled=Some(true), request_id=Some("pi-1")),
    Json::object({ "requestId": Json::string("pi-1"), "started": Json::boolean(true) }),
  )
  assert_eq(
    transport.last_request().unwrap().body_text(),
    "{\"spec\":\"npm:dodobit-time\",\"enabled\":true,\"requestId\":\"pi-1\"}",
  )
  let _ = client.install_status("pi-1")
  let _ = client.cancel_install("pi-1")
  assert_eq(transport.last_request().unwrap().body_text(), "{\"requestId\":\"pi-1\"}")
  let _ = client.inspect_plugin("npm:dodobit-time")
  assert_eq(transport.last_request().unwrap().body_text(), "{\"spec\":\"npm:dodobit-time\"}")
  assert_eq(client.list_plugin_versions("pack"), Json::array([Json::string("1.0.0")]))
  assert_eq(transport.last_request().unwrap().url, "http://127.0.0.1:1/api/plugins/versions?name=pack")
  let _ = client.set_plugin_enabled("pack", true)
  let _ = client.set_plugin_entry_enabled("pack", "e1", false)
  assert_eq(transport.last_request().unwrap().url, "http://127.0.0.1:1/api/plugins/pack/entries/e1/disable")
  let _ = client.plugin_detail("pack", language=Some("rust"))
  assert_eq(transport.last_request().unwrap().url, "http://127.0.0.1:1/api/plugins/pack/detail?language=rust")
  let _ = client.update_plugin("pack", version=Some("1.1.0"))
  assert_eq(transport.last_request().unwrap().body_text(), "{\"version\":\"1.1.0\"}")
  let _ = client.update_plugin("pack")
  assert_eq(transport.last_request().unwrap().body_text(), "{}")
  let _ = client.remove_plugin("pack")
  assert_eq(transport.last_request().unwrap().http_method, "DELETE")
}

///|
test "mcp and plugin-market methods build their requests" {
  let transport = MockTransport::new()
  transport.route("GET", "/api/mcp", envelope={ "ok": true, "data": { "servers": [] } })
  transport.route("POST", "/api/mcp", envelope={ "ok": true, "data": { "name": "fs", "connected": false } })
  transport.route("POST", "/api/mcp/fs/reconnect", envelope={ "ok": true, "data": {} })
  transport.route("DELETE", "/api/mcp/fs", envelope={ "ok": true, "data": {} })
  transport.route("GET", "/api/plugin-market/indexes", envelope={ "ok": true, "data": { "indexes": [] } })
  transport.route("POST", "/api/plugin-market/indexes", envelope={ "ok": true, "data": { "indexes": [] } })
  transport.route("POST", "/api/plugin-market/search", envelope={ "ok": true, "data": {} })
  transport.route("GET", "/api/plugin-market/detail", envelope={ "ok": true, "data": {} })
  let client = HarnessClient::new("http://127.0.0.1:1", transport)
  let _ = client.list_mcp_servers()
  let _ = client.add_mcp_server(
    Json::object({
      "name": Json::string("fs"),
      "command": Json::string("npx"),
      "args": Json::array([Json::string("-y"), Json::string("fs-mcp")]),
      "enabled": Json::boolean(false),
    }),
  )
  assert_eq(
    transport.last_request().unwrap().body_text(),
    "{\"name\":\"fs\",\"command\":\"npx\",\"args\":[\"-y\",\"fs-mcp\"],\"enabled\":false}",
  )
  let _ = client.reconnect_mcp_server("fs")
  let _ = client.remove_mcp_server("fs")
  assert_eq(transport.last_request().unwrap().http_method, "DELETE")
  let _ = client.list_market_indexes()
  let _ = client.set_market_indexes(["https://example/index.json"])
  assert_eq(transport.last_request().unwrap().body_text(), "{\"urls\":[\"https://example/index.json\"]}")
  let _ = client.search_market("https://example/index.json", "time", language=Some("go"))
  assert_eq(
    transport.last_request().unwrap().body_text(),
    "{\"url\":\"https://example/index.json\",\"query\":\"time\",\"language\":\"go\"}",
  )
  let _ = client.market_entry_detail("https://example/index.json", "time", version=Some("1.2.0"), language=Some("dart"))
  assert_eq(
    transport.last_request().unwrap().url,
    "http://127.0.0.1:1/api/plugin-market/detail?url=https%3A%2F%2Fexample%2Findex.json&name=time&version=1.2.0&language=dart",
  )
}

///|
test "providers, endpoint probe, config and policy build their payloads" {
  let transport = MockTransport::new()
  transport.route("GET", "/api/providers", envelope={ "ok": true, "data": { "providers": [], "activeProvider": None } })
  transport.route("PUT", "/api/providers", envelope={ "ok": true, "data": {} })
  transport.route("POST", "/api/providers/activate", envelope={ "ok": true, "data": {} })
  transport.route("GET", "/api/endpoint/models", envelope={ "ok": true, "data": { "url": "http://x/models", "models": [] } })
  transport.route("GET", "/api/config", envelope={ "ok": true, "data": { "mode": "mock", "hasApiKey": false } })
  transport.route("PUT", "/api/config", envelope={ "ok": true, "data": {} })
  transport.route("PUT", "/api/policy", envelope={ "ok": true, "data": {} })
  transport.route("POST", "/api/decisions/d1", envelope={ "ok": true, "data": { "delivered": true } })
  transport.route("POST", "/api/service/restart", envelope={ "ok": true, "data": { "restarted": true } })
  let client = HarnessClient::new("http://127.0.0.1:1", transport)
  let _ = client.list_providers()
  let _ = client.update_providers(
    Json::array([
      Json::object({
        "op": Json::string("set"),
        "route": Json::string("starter"),
        "profile": Json::object({ "baseUrl": Json::string("https://starter.example/v1") }),
      }),
      Json::object({ "op": Json::string("set-key"), "route": Json::string("starter"), "apiKey": Json::string("sk-1") }),
      Json::object({ "op": Json::string("unset-key"), "route": Json::string("starter") }),
      Json::object({ "op": Json::string("unset"), "route": Json::string("starter") }),
    ]),
  )
  assert_eq(
    transport.last_request().unwrap().body_text(),
    "{\"ops\":[{\"op\":\"set\",\"route\":\"starter\",\"profile\":{\"baseUrl\":\"https://starter.example/v1\"}},{\"op\":\"set-key\",\"route\":\"starter\",\"apiKey\":\"sk-1\"},{\"op\":\"unset-key\",\"route\":\"starter\"},{\"op\":\"unset\",\"route\":\"starter\"}]}",
  )
  let _ = client.activate_provider("starter", model=Some("starter-chat"))
  assert_eq(transport.last_request().unwrap().body_text(), "{\"route\":\"starter\",\"model\":\"starter-chat\"}")
  let _ = client.endpoint_models(
    Json::object({
      "baseURL": Json::string("http://x/v1"),
      "apiKey": Json::string("k"),
      "headers": Json::object({ "X-Lab": Json::string("1") }),
    }),
  )
  assert_eq(
    transport.last_request().unwrap().url,
    "http://127.0.0.1:1/api/endpoint/models?baseURL=http%3A%2F%2Fx%2Fv1&apiKey=k&headers=%7B%22X-Lab%22%3A%221%22%7D",
  )
  assert_eq(
    json_string_field(json_object(client.get_config()).unwrap(), "mode"),
    "mock",
  )
  let _ = client.update_config(Json::object({ "mode": Json::string("openai"), "model": Json::string("deepseek-chat") }))
  assert_eq(transport.last_request().unwrap().body_text(), "{\"mode\":\"openai\",\"model\":\"deepseek-chat\"}")
  let _ = client.set_policy("never")
  assert_eq(transport.last_request().unwrap().body_text(), "{\"policy\":\"never\"}")
  let _ = client.answer_decision("d1", Json::object({ "action": Json::string("allow") }))
  assert_eq(transport.last_request().unwrap().url, "http://127.0.0.1:1/api/decisions/d1")
  let _ = client.restart_service()
  assert_eq(transport.last_request().unwrap().url, "http://127.0.0.1:1/api/service/restart")
}

///|
test "percent_encode matches encodeURIComponent" {
  assert_eq(percent_encode("a b/c"), "a%20b%2Fc")
  assert_eq(percent_encode("保留-keep_1.~!*'()"), "%E4%BF%9D%E7%95%99-keep_1.~!*'()")
}

///|
test "debug url_path" {
  assert_eq(url_path("http://127.0.0.1:1/healthz"), "/healthz")
}

///|
test "debug mock direct" {
  let transport = MockTransport::new()
  transport.route("GET", "/healthz", envelope={ "ok": true, "data": Json::null() })
  let reply = transport.request("GET", "http://127.0.0.1:1/healthz", b"") catch { _ => abort("raised") }
  assert_eq(reply.status, 200)
}
