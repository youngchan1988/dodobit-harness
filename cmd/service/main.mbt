// The dodobit native service (host process). Mirrors dodobit-desktop
// `service/host.mjs` startup: data dir, worker spawn, seam channel, HTTP +
// WS server bound to 127.0.0.1, `HOST_READY port=<n>` on stdout.

///|
async fn main {
  let data_dir = match @env.get_env_var("DODOBIT_DATA_DIR") {
    Some(dir) => dir
    None => "\{@env.get_env_var("HOME").unwrap_or("~")}/.dodobit-harness"
  }
  let worker_path = match @env.get_env_var("DODOBIT_WORKER_PATH") {
    Some(path) => path
    None => {
      println("usage: DODOBIT_WORKER_PATH=<worker binary> [DODOBIT_SERVICE_PORT=31080]")
      @env.exit(2)
    }
  }
  let requested_port = match @env.get_env_var("DODOBIT_SERVICE_PORT") {
    Some(text) =>
      match parse_port(text) {
        Some(port) => port
        None => 31080
      }
    None => 31080
  }
  @host.prepare_data_dir(data_dir)
  let service = @host.Service::new(data_dir, worker_path)
  @async.with_task_group() <| group => {
    let _worker = @host.boot_service(group, service)
    group.spawn_bg(no_wait=true) <| () => {
      let _ = @host.serve_http(service, requested_port)
    }
    while true {
      @async.sleep(3600_000)
    }
  }
}

///|
fn parse_port(text : String) -> Int? {
  let trimmed = text.trim()
  if trimmed.is_empty() {
    return None
  }
  let mut value = 0
  let mut digits = 0
  for ch in trimmed {
    if ch >= '0' && ch <= '9' {
      value = value * 10 + ch.to_int() - '0'.to_int()
      digits = digits + 1
    } else {
      return None
    }
  }
  if digits == 0 || value > 65535 {
    None
  } else {
    Some(value)
  }
}
