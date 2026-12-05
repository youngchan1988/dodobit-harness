// The worker bridge: spawn the native worker binary, pump its control
// channel, expose `call` (one ABI export) and the event bus fan-out.
// Mirrors dodobit-desktop host.mjs's harness-worker wiring, minus the SAB
// (the seam channel replaced it).

///|
pub struct Worker {
  proc : @process.Process
  stdin : @process.WriteToProcess
  pending : Map[String, @async.Queue[@proto.ControlFrame]]
  ready : @async.Queue[Json]
  bus : EventBus
  mut counter : Int
  mut alive : Bool
  /// Last worker-pushed abi_status payload (healthz reads it mid-turn).
  mut status : Json
}

///|
/// Spawn the worker, start its pumps, and the boot handshake
/// (`init` → `ready`). Raises when the worker dies before becoming ready.
pub async fn Worker::boot(
  group : @async.TaskGroup[Unit],
  service : Service,
  seam_port : Int,
) -> Worker raise {
  let (worker_stdin, stdin_write) = @process.write_to_process()
  let (stdout_read, stdout_write) = @process.read_from_process()
  let (stderr_read, stderr_write) = @process.read_from_process()
  let env : Map[String, String] = Map::new()
  env["DODOBIT_SEAM_PORT"] = seam_port.to_string()
  let proc = @process.spawn(
    group,
    service.worker_path,
    [],
    extra_env=env,
    stdin=worker_stdin,
    stdout=stdout_write,
    stderr=stderr_write,
  )
  let worker : Worker = {
    proc,
    stdin: stdin_write,
    pending: Map::new(),
    ready: @async.Queue::Queue(kind=@aqueue.Unbounded),
    bus: service.bus,
    counter: 0,
    alive: true,
    status: Json::null(),
  }
  group.spawn_bg(no_wait=true) <| () => {
    pump_stdout(worker, stdout_read)
  }
  group.spawn_bg(no_wait=true) <| () => {
    pump_stderr(stderr_read)
  }
  group.spawn_bg(no_wait=true) <| () => {
    let _code = proc.wait()
    worker.alive = false
    // Fail every pending call; unblock the ready waiter.
    let failed = @proto.Result("", false, Json::string("worker exited"))
    for _, queue in worker.pending {
      queue.put(failed) catch {
        _ => ()
      }
    }
    worker.ready.put(Json::null()) catch {
      _ => ()
    }
  }
  // Boot handshake: send init, wait for ready.
  let init_line = "\{@proto.encode_control(@proto.Init(service.init_config()))}\n"
  worker.stdin.write(init_line)
  let status = worker.ready.get()
  if status is Json::Null {
    raise Failure("worker exited during boot")
  }
  eprintln_host("worker ready: \{status}")
  worker
}

///|
async fn pump_stdout(worker : Worker, reader : &@io.Reader) -> Unit {
  while worker.alive {
    let line = reader.read_until("\n")
    match line {
      None => return
      Some(text) => {
        let trimmed = text.trim().to_string()
        if trimmed.is_empty() {
          continue
        }
        dispatch_control(worker, trimmed)
      }
    }
  }
}

///|
async fn dispatch_control(worker : Worker, line : String) -> Unit {
  let frame : @proto.ControlFrame = try {
    @proto.parse_control_line(line)
  } catch {
    error => {
      eprintln_host("bad worker control line: \{error}")
      return
    }
  }
  match frame {
    @proto.Event(json) => worker.bus.publish(json)
    @proto.Log(text) => eprintln_host("worker: \{text}")
    @proto.Ready(status) => {
      // The status payload rides as a full abi envelope; cache the inner
      // `data` object (healthz spreads it unwrapped, like the JS host).
      worker.status = status_data(status)
      worker.ready.put(status) catch {
        _ => ()
      }
    }
    @proto.Status(status) => worker.status = status_data(status)
    @proto.Result(id, _, _) =>
      match worker.pending.get(id) {
        Some(queue) => {
          let _ = worker.pending.remove(id)
          queue.put(frame) catch {
            _ => ()
          }
        }
        None => eprintln_host("worker result for unknown call \{id}")
      }
    @proto.Fatal(message) => {
      eprintln_host("worker fatal: \{message}")
      worker.alive = false
    }
    @proto.Init(_) | @proto.Call(_, _, _) | @proto.Config(_) => ()
  }
}

///|
async fn pump_stderr(reader : &@io.Reader) -> Unit {
  while true {
    let line = reader.read_until("\n")
    match line {
      None => return
      Some(text) => eprintln_host("worker! \{text.trim()}")
    }
  }
}

///|
/// Send one ABI call and its result. Returns the result payload; a
/// transport-level failure raises.
pub async fn Worker::call(
  self : Worker,
  fn_name : String,
  args : Array[String],
) -> Json raise {
  self.counter = self.counter + 1
  let id = "c\{self.counter}"
  let queue : @async.Queue[@proto.ControlFrame] = @async.Queue::Queue(
    kind=@aqueue.Unbounded,
  )
  self.pending[id] = queue
  let frame = @proto.Call(id, fn_name, args)
  self.stdin.write("\{@proto.encode_control(frame)}\n")
  let reply = queue.get()
  match reply {
    @proto.Result(_, ok, payload) =>
      if ok {
        payload
      } else {
        raise Failure("worker call \{fn_name} failed: \{payload}")
      }
    _ => raise Failure("unexpected reply for call \{fn_name}")
  }
}

///|
/// Shut the worker down: close stdin (orderly), kill the process (the open
/// child stdio pipes are libuv handles that would keep the runtime loop
/// alive otherwise).
pub fn Worker::shutdown(self : Worker) -> Unit {
  self.alive = false
  self.proc.cancel()
}

///|
fn status_data(envelope : Json) -> Json {
  match envelope {
    Object(fields) => fields.get("data").unwrap_or(envelope)
    _ => envelope
  }
}

///|
/// Host-side diagnostics line (stderr; never a protocol channel).
pub async fn eprintln_host(text : String) -> Unit {
  @stdio.stderr.write("\{text}\n")
}
