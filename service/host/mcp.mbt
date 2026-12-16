// The MCP manager (mcp-manager.mjs port): stdio JSON-RPC 2.0 children,
// initialize handshake, tools/list cache, tools/call bridge, statuses.
// Config rides config.mcpServers; changes only reach the harness at the
// next restart (abi_init manifest), hence restartRequired in route replies.

///|
pub struct McpServer {
  name : String
  command : String
  args : Array[String]
  env : Map[String, String]
  cwd : String
  enabled : Bool
  mut status : String
  mut pid : Int
  mut tools : Array[Json]
  stderr_tail : String
  /// Live stdio pipe ends while connected (None = stopped).
  mut stdin_w : @process.WriteToProcess?
  mut stdout_r : @process.ReadFromProcess?
}

///|
/// The MCP registry + config persistence lock.
pub struct McpRegistry {
  lock : @async.Mutex
  servers : Map[String, McpServer]
  mut next_call_id : Int
}

///|
pub fn McpRegistry::new() -> McpRegistry {
  { lock: @async.Mutex::Mutex(), servers: Map::new(), next_call_id: 100 }
}

///|
pub fn Service::mcp_registry(self : Service) -> McpRegistry {
  match self.mcp.val {
    Some(registry) => registry
    None => {
      let registry = McpRegistry::new()
      self.mcp.val = Some(registry)
      registry
    }
  }
}

///|
pub fn Service::config_path(self : Service) -> String {
  "\{self.data_dir}/config.json"
}

///|
pub async fn mcp_snapshot(service : Service) -> Json {
  let registry = service.mcp_registry()
  registry.lock.acquire()
  let servers : Array[Json] = []
  for _, server in registry.servers {
    servers.push(
      Json::object({
        "name": Json::string(server.name),
        "transport": Json::string("stdio"),
        "command": Json::string(server.command),
        "args": Json::array(server.args.map(fn(a) { Json::string(a) })),
        "envKeys": Json::array(
          server.env.iter().map(fn(kv) { Json::string(kv.0) }).collect(),
        ),
        "cwd": Json::string(server.cwd),
        "enabled": Json::boolean(server.enabled),
        "status": Json::string(server.status),
        "pid": match server.pid {
          0 => Json::null()
          pid => Json::number(pid.to_double())
        },
        "tools": Json::array(server.tools),
      }),
    )
  }
  registry.lock.release()
  Json::object({ "servers": Json::array(servers) })
}

///|
pub async fn mcp_add(service : Service, payload : Json) -> Json raise {
  let name = json_string(payload, "name")
  let command = json_string(payload, "command")
  if name == "" || command == "" {
    raise Failure("mcp/invalid-config")
  }
  let args : Array[String] = match payload {
    Object(fields) =>
      match fields.get("args") {
        Some(Array(items)) =>
          items.filter_map(fn(item) {
            match item {
              String(text) => Some(text)
              _ => None
            }
          })
        _ => []
      }
    _ => []
  }
  let env : Map[String, String] = Map::new()
  match payload {
    Object(fields) =>
      match fields.get("env") {
        Some(Object(entries)) =>
          for key, value in entries {
            match value {
              String(text) => {
                let _ = env.set(key, text)
              }
              _ => ()
            }
          }
        _ => ()
      }
    _ => ()
  }
  let cwd = json_string(payload, "cwd")
  let enabled = !(payload is Object(fields) && fields.get("enabled") is Some(False))
  let server : McpServer = {
    name,
    command,
    args,
    env,
    cwd,
    enabled,
    status: "starting",
    pid: 0,
    tools: [],
    stderr_tail: "",
    stdin_w: None,
    stdout_r: None,
  }
  let registry = service.mcp_registry()
  registry.lock.acquire()
  registry.servers[name] = server
  registry.lock.release()
  persist_mcp_config(service)
  let connect = mcp_connect(service, name)
  ok_add_reply(name, connect)
}

///|
fn ok_add_reply(name : String, connect : Json) -> Json {
  let fields : Map[String, Json] = Map::new()
  let _ = fields.set("name", Json::string(name))
  match connect {
    Object(entries) =>
      for key, value in entries {
        let _ = fields.set(key, value)
      }
    _ => ()
  }
  let _ = fields.set("restartRequired", Json::boolean(true))
  Json::object(fields)
}

///|
/// Spawn the stdio child and perform the initialize + tools/list handshake
/// (15 s caps like the reference).
async fn mcp_connect(service : Service, name : String) -> Json raise {
  let registry = service.mcp_registry()
  registry.lock.acquire()
  let server = match registry.servers.get(name) {
    Some(server) => server
    None => {
      registry.lock.release()
      raise Failure("mcp/unknown-server")
    }
  }
  let group = match service.group.val {
    Some(group) => group
    None => {
      registry.lock.release()
      raise Failure("service group not ready")
    }
  }
  registry.lock.release()
  let (in_r, in_w) = @process.write_to_process()
  let (out_r, out_w) = @process.read_from_process()
  let (err_r, err_w) = @process.read_from_process()
  let env : Map[String, String] = Map::new()
  for key, value in server.env {
    let _ = env.set(key, value)
  }
  let spawn_result : @process.Process = try {
    if server.cwd != "" {
      @process.spawn(
        group,
        server.command,
        server.args,
        extra_env=env,
        cwd=server.cwd,
        stdin=in_r,
        stdout=out_w,
        stderr=err_w,
        no_wait=true,
      )
    } else {
      @process.spawn(
        group,
        server.command,
        server.args,
        extra_env=env,
        stdin=in_r,
        stdout=out_w,
        stderr=err_w,
        no_wait=true,
      )
    }
  } catch {
    error => {
      registry.lock.acquire()
      server.status = "error"
      registry.lock.release()
      raise Failure("mcp spawn failed: \{error_text(error)}")
    }
  }
  registry.lock.acquire()
  server.pid = spawn_result.pid
  server.stdin_w = Some(in_w)
  server.stdout_r = Some(out_r)
  server.status = "starting"
  registry.lock.release()
  group.spawn_bg(no_wait=true) <| () => {
    drain_stderr(err_r)
  }
  group.spawn_bg(no_wait=true) <| () => {
    let code = spawn_result.wait()
    registry.lock.acquire()
    server.status = if code == 0 { "stopped" } else { "crashed" }
    registry.lock.release()
  }
  // handshake: initialize → initialized notify → tools/list
  let init_request : Json = Json::object({
    "jsonrpc": Json::string("2.0"),
    "id": Json::number(1.0),
    "method": Json::string("initialize"),
    "params": Json::object({
      "protocolVersion": Json::string("2024-11-05"),
      "capabilities": Json::object(Map::new()),
      "clientInfo": Json::object({
        "name": Json::string("dodobit-harness"),
        "version": Json::string("0.1.0"),
      }),
    }),
  })
  let _ = in_w.write("\{init_request.stringify()}\n")
  let init_reply = @async.with_timeout(15000, fn() {
    read_jsonrpc_line(out_r)
  }) catch {
    _ => {
      registry.lock.acquire()
      server.status = "error"
      registry.lock.release()
      raise Failure("mcp initialize timed out")
    }
  }
  let initialized_note : Json = Json::object({
    "jsonrpc": Json::string("2.0"),
    "method": Json::string("notifications/initialized"),
  })
  let _ = in_w.write("\{initialized_note.stringify()}\n")
  let tools_request : Json = Json::object({
    "jsonrpc": Json::string("2.0"),
    "id": Json::number(2.0),
    "method": Json::string("tools/list"),
    "params": Json::object(Map::new()),
  })
  let _ = in_w.write("\{tools_request.stringify()}\n")
  let tools_reply = @async.with_timeout(15000, fn() {
    read_jsonrpc_line(out_r)
  }) catch {
    _ => Json::null()
  }
  let tools : Array[Json] = match tools_reply {
    Object(fields) =>
      match fields.get("result") {
        Some(Object(result)) =>
          match result.get("tools") {
            Some(Array(items)) => items
            _ => []
          }
        _ => []
      }
    _ => []
  }
  registry.lock.acquire()
  server.status = "ready"
  server.tools = tools
  registry.lock.release()
  Json::object({ "connected": Json::boolean(true) })
}

///|
/// Read one JSON-RPC line from a child's stdout, skipping notifications.
async fn read_jsonrpc_line(reader : &@io.Reader) -> Json raise {
  let value = while true {
    let line = reader.read_until("\n")
    match line {
      None => raise Failure("mcp child closed stdout")
      Some(text) => {
        let trimmed = text.trim().to_string()
        if trimmed == "" {
          continue
        }
        let parsed : Json = try {
          @json.parse(trimmed)
        } catch {
          _ => continue
        }
        match parsed {
          Object(fields) =>
            match fields.get("id") {
              Some(_) => break parsed
              None => continue
            }
          _ => continue
        }
      }
    }
  } nobreak {
    raise Failure("mcp child closed stdout")
  }
  value
}

///|
async fn drain_stderr(reader : &@io.Reader) -> Unit {
  while true {
    let line = reader.read_until("\n")
    match line {
      None => return
      Some(_) => ()
    }
  }
}

///|
pub async fn mcp_reconnect(service : Service, name : String) -> Json raise {
  let connect = mcp_connect(service, name)
  ok_add_reply(name, connect)
}

///|
pub async fn mcp_remove(service : Service, name : String) -> Json raise {
  let registry = service.mcp_registry()
  registry.lock.acquire()
  let removed = registry.servers.contains(name)
  if removed {
    let _ = registry.servers.remove(name)
  }
  registry.lock.release()
  if !removed {
    raise Failure("mcp/unknown-server")
  }
  persist_mcp_config(service)
  let fields : Map[String, Json] = Map::new()
  let _ = fields.set("removed", Json::boolean(true))
  let _ = fields.set("restartRequired", Json::boolean(true))
  Json::object(fields)
}

///|
/// Persist mcpServers into config.json (name → {transport, command, args,
/// env, cwd, enabled}); the transport/status fields never persist.
pub async fn persist_mcp_config(service : Service) -> Unit {
  let registry = service.mcp_registry()
  registry.lock.acquire()
  let servers : Map[String, Json] = Map::new()
  for _, server in registry.servers {
    servers[server.name] = Json::object({
      "transport": Json::string("stdio"),
      "command": Json::string(server.command),
      "args": Json::array(server.args.map(fn(a) { Json::string(a) })),
      "env": {
        let env_json : Map[String, Json] = Map::new()
        for key, value in server.env {
          let _ = env_json.set(key, Json::string(value))
        }
        Json::object(env_json)
      },
      "cwd": Json::string(server.cwd),
      "enabled": Json::boolean(server.enabled),
    })
  }
  registry.lock.release()
  let runtime = service.config.val
  let fields : Map[String, Json] = match runtime {
    Object(entries) => entries
    _ => Map::new()
  }
  let _ = fields.set("mcpServers", Json::object(servers))
  service.config.val = Json::object(fields)
  let _ = @fs.write_file(service.config_path(), service.config.val.stringify()) catch {
    _ => ()
  }
}

///|
/// Serve the worker's mcp_tool exec op: qualified name
/// `mcp__<server>__<tool>` → tools/call → joined text blocks.
pub async fn mcp_call(service : Service, server_name : String, tool : String, args : Json) -> String raise {
  let registry = service.mcp_registry()
  registry.lock.acquire()
  let server = match registry.servers.get(server_name) {
    Some(server) => server
    None => {
      registry.lock.release()
      raise Failure("mcp server \"\{server_name}\" is not registered")
    }
  }
  registry.lock.release()
  if server.status != "ready" {
    // self-heal once, like the reference
    let _ = mcp_connect(service, server_name)
  }
  let group = match service.group.val {
    Some(group) => group
    None => raise Failure("service group not ready")
  }
  registry.lock.acquire()
  let pipes = (server.stdin_w, server.stdout_r)
  registry.lock.release()
  let (in_w, out_r) = match pipes {
    (Some(writer), Some(reader)) => (writer, reader)
    _ => raise Failure("mcp server \"\{server_name}\" is not connected")
  }
  let _ = group
  let call : Json = Json::object({
    "jsonrpc": Json::string("2.0"),
    "id": Json::number(registry.next_call_id.to_double()),
    "method": Json::string("tools/call"),
    "params": Json::object({
      "name": Json::string(tool),
      "arguments": args,
    }),
  })
  registry.next_call_id = registry.next_call_id + 1
  in_w.write("\{call.stringify()}\n")
  let reply = @async.with_timeout(60000, fn() {
    read_jsonrpc_line(out_r)
  }) catch {
    _ => raise Failure("mcp tool call timed out")
  }
  match reply {
    Object(fields) =>
      match fields.get("result") {
        Some(result) => {
          let is_error = result is Object(r) && r.get("isError") is Some(True)
          let text = jsonrpc_text_of(result)
          if is_error {
            raise Failure("mcp tool call returned an error: \{text}")
          } else {
            let data : Map[String, Json] = Map::new()
            let _ = data.set("text", Json::string(text))
            Json::object({
              "ok": Json::boolean(true),
              "data": Json::object(data),
            }).stringify()
          }
        }
        None =>
          match fields.get("error") {
            Some(err) =>
              raise Failure(
                "mcp tool call failed: \{json_string(err, "message")}",
              )
            _ => raise Failure("mcp tool call returned no result")
          }
      }
    _ => raise Failure("mcp tool call reply is not an object")
  }
}

///|
fn jsonrpc_text_of(result : Json) -> String {
  match result {
    Object(fields) =>
      match fields.get("content") {
        Some(Array(blocks)) => {
          let parts : Array[String] = []
          for block in blocks {
            match block {
              Object(block_fields) =>
                match block_fields.get("text") {
                  Some(String(text)) => parts.push(text)
                  _ => ()
                }
              _ => ()
            }
          }
          parts.join("\n")
        }
        _ => ""
      }
    _ => ""
  }
}

///|
fn ok_envelope_str(text : String) -> String {
  Json::object({
    "ok": Json::boolean(true),
    "data": Json::string(text),
  }).stringify()
}

///|
/// Update the persisted config's market indexes + active provider helpers.
pub async fn persist_config(service : Service) -> Unit {
  let _ = @fs.write_file(service.config_path(), service.config.val.stringify()) catch {
    _ => ()
  }
}
