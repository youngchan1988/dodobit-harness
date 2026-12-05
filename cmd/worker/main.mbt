// The native service's worker process: the harness ABI embedded in a
// synchronous MoonBit binary. Mirrors dodobit-desktop's harness-worker.mjs +
// wasm module as one native process:
//
// - boots the world through `abi_init_with_io` with a seam record whose
//   crossings ride one blocking loopback connection to the async host
//   (seam socket; the JS equivalents were the SAB + parentPort bridges),
// - serves the control channel on stdin/stdout (NDJSON, see service/proto),
// - keeps the LLM seam's live-streaming shape: chunk lines feed the running
//   attempt re-entrantly through `abi_llm_stream_feed` while the request is
//   parked (the JS llm-fetch child pump did exactly this).

///|
fn main {
  @shim.shim_init()
  let port : Int32 = match @env.get_env_var("DODOBIT_SEAM_PORT") {
    Some(text) =>
      match parse_port(text) {
        Some(port) => port
        None => {
          let _ = @shim.shim_eprintln("bad DODOBIT_SEAM_PORT: \{text}")
          @env.exit(2)
        }
      }
    None => {
      let _ = @shim.shim_eprintln("DODOBIT_SEAM_PORT is not set")
      @env.exit(2)
    }
  }
  let conn = match @shim.ShimConn::connect(port) {
    Some(conn) => conn
    None => {
      let _ = @shim.shim_eprintln("seam connect to 127.0.0.1:\{port} failed")
      @env.exit(3)
    }
  }
  serve_control(conn)
}

///|
fn parse_port(text : String) -> Int32? {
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
  if digits == 0 || value <= 0 || value > 65535 {
    None
  } else {
    Some(value)
  }
}

///|
/// The control-channel service loop. Returns when stdin hits EOF (host
/// shutdown).
fn serve_control(conn : @shim.ShimConn) -> Unit {
  let io = build_host_io(conn)
  let stdin = @shim.ShimStdin::new()
  while true {
    match stdin.read_line() {
      None => return
      Some(line) =>
        if !line.trim().is_empty() {
          handle_control_line(io, conn, line)
        }
    }
  }
}

///|
fn handle_control_line(
  io : @abi.HostIo,
  conn : @shim.ShimConn,
  line : String,
) -> Unit {
  let frame : @proto.ControlFrame = try {
    @proto.parse_control_line(line)
  } catch {
    error => {
      let _ = @shim.shim_eprintln("bad control line: \{error}")
      return
    }
  }
  match frame {
    @proto.Init(config) => {
      let _ = @abi.abi_init_with_io(io, config.stringify())
      let status = @abi.abi_status("")
      let status_json : Json = try {
        @json.parse(status)
      } catch {
        _ => Json::null()
      }
      let _ = @shim.shim_write_line(
        @proto.encode_control(@proto.Ready(status_json)),
      )
    }
    @proto.Call(id, fn_name, args) => {
      match dispatch_abi(fn_name, args) {
        Ok(raw) => {
          let payload : Json = try {
            @json.parse(raw)
          } catch {
            _ => Json::string(raw)
          }
          let _ = @shim.shim_write_line(
            @proto.encode_control(@proto.Result(id, true, payload)),
          )
          // Fresh status for the host's healthz (cached, never queried
          // mid-turn).
          let status = @abi.abi_status("")
          let status_json : Json = try {
            @json.parse(status)
          } catch {
            _ => Json::null()
          }
          let _ = @shim.shim_write_line(
            @proto.encode_control(@proto.Status(status_json)),
          )
        }
        Err(message) => {
          let _ = @shim.shim_write_line(
            @proto.encode_control(@proto.Result(id, false, Json::string(message))),
          )
        }
      }
    }
    @proto.Config(config) => {
      // No reply, mirroring the JS config push; failures land in warnings.
      let _ = @abi.abi_set_llm_config(config.stringify())
    }
    @proto.Ready(_) => ()
    @proto.Status(_) => ()
    @proto.Result(_, _, _) => ()
    @proto.Event(_) => ()
    @proto.Log(_) => ()
    @proto.Fatal(_) => ()
  }
  let _ = conn
}

///|
/// Dispatch one control `call` to the ABI export of the same name. Every ABI
/// export returns its JSON envelope string and never raises; the Err case is
/// for host-side bugs (unknown fn, wrong arity).
fn dispatch_abi(
  fn_name : String,
  args : Array[String],
) -> Result[String, String] {
  fn arg(index : Int) -> String {
    match args.get(index) {
      Some(text) => text
      None => ""
    }
  }
  match fn_name {
    "abi_create_session" => Ok(@abi.abi_create_session(arg(0)))
    "abi_send_message" => Ok(@abi.abi_send_message(arg(0), arg(1)))
    "abi_send_message_parts" => Ok(@abi.abi_send_message_parts(arg(0), arg(1)))
    "abi_list_sessions" => Ok(@abi.abi_list_sessions(arg(0)))
    "abi_get_session" => Ok(@abi.abi_get_session(arg(0)))
    "abi_rename_session" => Ok(@abi.abi_rename_session(arg(0), arg(1)))
    "abi_delete_session" => Ok(@abi.abi_delete_session(arg(0)))
    "abi_fork_session" => Ok(@abi.abi_fork_session(arg(0), arg(1)))
    "abi_compact_session" => Ok(@abi.abi_compact_session(arg(0)))
    "abi_set_llm_config" => Ok(@abi.abi_set_llm_config(arg(0)))
    "abi_set_approval_policy" => Ok(@abi.abi_set_approval_policy(arg(0)))
    "abi_set_tool_mode" => Ok(@abi.abi_set_tool_mode(arg(0), arg(1)))
    "abi_status" => Ok(@abi.abi_status(arg(0)))
    "abi_list_skills" => Ok(@abi.abi_list_skills(arg(0)))
    "abi_ptc_dispatch" => Ok(@abi.abi_ptc_dispatch(arg(0)))
    "abi_llm_stream_feed" => Ok(@abi.abi_llm_stream_feed(arg(0)))
    unknown => Err("unknown abi fn: \{unknown}")
  }
}

///|
/// The cancellation record set the JS host produced for a cancelled stream
/// (harness-worker.mjs `cancelledChunks`): the loop turns it into a
/// cancelled turn end.
const CANCELLED_CHUNKS : String = "[{\"t\":\"finish\",\"i\":0,\"r\":\"error\",\"message\":\"cancelled by user\",\"code\":\"cancelled\"}]"

///|
/// The error envelope shape for a dead seam connection.
fn seam_lost_response() -> String {
  error_envelope("worker seam connection lost")
}

///|
fn error_envelope(message : String) -> String {
  let fields : Map[String, Json] = Map::new()
  fields["ok"] = Json::boolean(false)
  fields["error"] = Json::string(message)
  Json::object(fields).stringify()
}

///|
fn build_host_io(conn : @shim.ShimConn) -> @abi.HostIo {
  {
    emit: fn(json) {
      try {
        let payload = @json.parse(json)
        let _ = @shim.shim_write_line(@proto.encode_control(@proto.Event(payload)))
      } catch {
        _ => {
          let _ = @shim.shim_eprintln("emit decode failed")
        }
      }
    },
    llm_request: fn(request) { llm_over_seam(conn, request) },
    now_ms: fn() { @shim.shim_now_ms() },
    read_session_file: fn(id) { fs_seam(conn, "read", id, "") },
    write_session_file: fn(id, content) {
      let _ = fs_seam(conn, "write", id, content)
    },
    append_session_file: fn(id, content) {
      let _ = fs_seam(conn, "append", id, content)
    },
    list_session_ids: fn(_unused) { fs_seam(conn, "list", "", "") },
    remove_session_file: fn(id) { let _ = fs_seam(conn, "remove", id, "") },
    decision_request: fn(json) { decision_over_seam(conn, json) },
    exec: fn(request) { exec_over_seam(conn, request) },
  }
}

///|
fn fs_seam(
  conn : @shim.ShimConn,
  op : String,
  session_id : String,
  content : String,
) -> String {
  let request = @proto.Fs(next_seam_id(), op, session_id, content)
  if !conn.send_line(@proto.encode_seam_request(request)) {
    return ""
  }
  match seam_final(conn) {
    Some((ok, raw, _error)) =>
      // read: raw = file content ("" = missing); write/append/remove: raw is
      // unused; list: raw = the ids JSON array.
      if op == "read" && !ok {
        ""
      } else {
        raw
      }
    None => ""
  }
}

///|
fn exec_over_seam(conn : @shim.ShimConn, request : String) -> String {
  if !conn.send_line(@proto.encode_seam_request(@proto.Exec(next_seam_id(), request))) {
    return error_envelope("worker seam connection lost")
  }
  match seam_final(conn) {
    Some((ok, raw, error)) =>
      if ok {
        raw
      } else {
        error_envelope(error)
      }
    None => error_envelope("worker seam connection lost")
  }
}

///|
fn decision_over_seam(conn : @shim.ShimConn, payload : String) -> String {
  if !conn.send_line(
      @proto.encode_seam_request(@proto.Decision(next_seam_id(), payload)),
    ) {
    // A lost host degrades to cancellation (the ABI's documented fallback).
    return "{\"action\":\"cancel\"}"
  }
  match seam_final(conn) {
    Some((ok, raw, _error)) =>
      if ok && raw != "" {
        raw
      } else {
        "{\"action\":\"cancel\"}"
      }
    None => "{\"action\":\"cancel\"}"
  }
}

///|
/// One LLM dispatch over the seam: stream chunk lines feed the live attempt
/// re-entrantly; the final reply carries the full record array (ignored when
/// chunks were fed, exactly like the JS host contract).
fn llm_over_seam(conn : @shim.ShimConn, request : String) -> String {
  let id = next_seam_id()
  if !conn.send_line(@proto.encode_seam_request(@proto.Llm(id, request))) {
    return seam_lost_response()
  }
  let outcome = while true {
    let line = match conn.recv_line() {
      Some(line) => line
      None => break seam_lost_response()
    }
    let reply : @proto.SeamReply = try {
      @proto.parse_seam_reply(line)
    } catch {
      error => {
        let _ = @shim.shim_eprintln("bad seam reply: \{error}")
        continue
      }
    }
    let settled : String? = match reply {
      @proto.Chunk(chunk_id, chunk_line) =>
        if chunk_id == id {
          // Feed the live attempt mid-request, mirroring the JS host's
          // re-entrant abi_llm_stream_feed calls from the llm child pump.
          let _ = @abi.abi_llm_stream_feed(chunk_line)
          None
        } else {
          None
        }
      @proto.Abort(abort_id) =>
        if abort_id == id {
          Some(CANCELLED_CHUNKS)
        } else {
          None
        }
      @proto.Final(final_id, ok, raw, error) =>
        if final_id == id {
          if ok {
            Some(raw)
          } else {
            let fields : Map[String, Json] = Map::new()
            fields["error"] = Json::string(error)
            Some(Json::object(fields).stringify())
          }
        } else {
          None
        }
    }
    match settled {
      Some(text) => break text
      None => continue
    }
  } nobreak {
    seam_lost_response()
  }
  outcome
}

///|
/// Read one Final reply off the seam connection, skipping noise.
fn seam_final(conn : @shim.ShimConn) -> (Bool, String, String)? {
  let outcome = while true {
    let line = match conn.recv_line() {
      Some(line) => line
      None => break None
    }
    let reply : @proto.SeamReply = try {
      @proto.parse_seam_reply(line)
    } catch {
      _ => continue
    }
    match reply {
      @proto.Final(_, ok, raw, error) => break Some((ok, raw, error))
      _ => continue
    }
  } nobreak {
    None
  }
  outcome
}

///|
let seam_counter : Ref[Int] = Ref(0)

///|
fn next_seam_id() -> String {
  seam_counter.val = seam_counter.val + 1
  "q\{seam_counter.val}"
}
