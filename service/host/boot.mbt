// Boot assembly: seam listener, worker spawn + handshake, event wiring.
// The HTTP surface arrives with the route milestone; this module is what
// `cmd/service` runs today and what integration tests drive.

///|
pub async fn boot_service(
  group : @async.TaskGroup[Unit],
  service : Service,
) -> Worker raise {
  service.group.val = Some(group)
  service.boot_ms = @async.now()
  // Load persisted config.json (mode/provider/model/baseUrl/apiKey/headers/
  // compactionThreshold/mcpServers/pluginMarketIndexes) and workspaces.json.
  service.load_config_from_disk()
  let registry = service.workspace_registry()
  registry.load(service.workspaces_path())
  // 1. Seam listener on an ephemeral loopback port (worker connects out).
  let listener = @socket.TcpServer::TcpServer(
    @socket.Addr::parse("127.0.0.1:0"),
  )
  let port = listener.addr().port()
  service.seam_port.val = port
  // 2. Accept loop for the worker's seam connection.
  group.spawn_bg(no_wait=true) <| () => {
    serve_seams(group, service, listener)
  }
  // 3. Spawn the worker and complete the init handshake.
  let worker = Worker::boot(group, service, port)
  service.worker.val = Some(worker)
  worker
}

///|
/// The booted worker (for shutdown and status checks).
pub fn service_worker(service : Service) -> Worker? {
  service.worker.val
}

///|
/// Run one ABI call against the booted worker, with the busy-session
/// attribution the LLM/approval seams rely on (the JS worker's
/// currentSessionId). `session` is "" for session-less calls.
pub async fn service_call(
  service : Service,
  session : String,
  fn_name : String,
  args : Array[String],
) -> Json raise {
  match service.worker.val {
    Some(worker) => {
      let previous = service.busy_session
      service.busy_session = session
      let result = worker.call(fn_name, args) catch {
        error => {
          service.busy_session = previous
          raise error
        }
      }
      service.busy_session = previous
      result
    }
    None => raise Failure("worker is not running")
  }
}
