// Wire protocol between the native service's host and worker processes.
//
// Topology mirrors the dodobit-desktop Node service: the host (async MoonBit,
// HTTP + WebSocket + registries) spawns the worker (sync MoonBit linking the
// harness `abi`) as a child process. Two channels connect them:
//
// 1. Control channel — the worker's stdin/stdout, newline-delimited JSON.
//    Host→worker: `init` (boot config), `call` (one ABI export), `config`
//    (runtime LLM config push). Worker→host: `ready`, `result`, `event`
//    (verbatim emit payloads), `log`, `warning`, `fatal`.
// 2. Seam channel — one TCP connection on 127.0.0.1, NDJSON both ways. The
//    worker's blocking seam closures write a request and block on the reply;
//    the async host serves them concurrently (fs, exec, LLM streaming,
//    decisions). Correlated by request id; the worker is strictly sequential
//    so at most one blocking request is outstanding.
//
// Pure codec: both sides (and tests) share this package; no IO here.

///|
/// One decoded control-channel frame.
pub(all) enum ControlFrame {
  /// Boot: the full `abi_init` config object
  /// (`{provider, model, compactionThreshold?, plugins?, mcp?}`).
  Init(Json)
  /// One ABI export invocation. `args` are the JSON strings the export takes
  /// (arity per `fn`); the reply carries the export's JSON string result.
  Call(String, String, Array[String])
  /// Runtime config push (same shape the JS host sends): the worker applies
  /// `abi_set_llm_config` and keeps it for the next LLM seam dispatch.
  Config(Json)
  /// Worker finished booting; `status` is the initial `abi_status` payload.
  Ready(Json)
  /// Fresh `abi_status` payload pushed after each completed call so the
  /// host's healthz stays live mid-turn (the JS worker's `status` messages).
  Status(Json)
  /// Result of one `Call`: the export's JSON return value, or the
  /// worker-side failure text (worker crashed mid-call style).
  Result(String, Bool, Json)
  /// One verbatim emit payload from the harness (`session-event`,
  /// `agent-notification`, `warning`, ...). The host forwards it to the WS
  /// hub untouched.
  Event(Json)
  /// Log/warning line from the worker (non-protocol chatter or a harness
  /// warning notice).
  Log(String)
  /// Fatal worker error: the host tears down and reports.
  Fatal(String)
}

///|
/// Parse one control-channel line. Unrecognized shapes raise; the caller
/// decides whether that kills the channel or degrades to a log line.
pub fn parse_control_line(line : String) -> ControlFrame raise {
  let value = @json.parse(line)
  guard value is Object(fields) else {
    raise Failure("control frame is not an object")
  }
  match fields.get("type") {
    Some(String("init")) =>
      match fields.get("config") {
        Some(config) => Init(config)
        None => raise Failure("init frame missing config")
      }
    Some(String("call")) => {
      let id = string_field(fields, "id")
      let fn_name = string_field(fields, "fn")
      let args : Array[String] = match fields.get("args") {
        Some(Array(items)) =>
          items.map(fn(item) {
            match item {
              String(text) => text
              other => other.stringify()
            }
          })
        _ => []
      }
      Call(id, fn_name, args)
    }
    Some(String("config")) =>
      match fields.get("config") {
        Some(config) => Config(config)
        None => raise Failure("config frame missing config")
      }
    Some(String("ready")) =>
      Ready(fields.get("status").unwrap_or(Json::null()))
    Some(String("status")) =>
      Status(fields.get("status").unwrap_or(Json::null()))
    Some(String("result")) => {
      let id = string_field(fields, "id")
      let ok = fields.get("ok") is Some(True)
      let payload = fields.get(if ok { "data" } else { "error" }).unwrap_or(
        Json::null(),
      )
      Result(id, ok, payload)
    }
    Some(String("event")) =>
      match fields.get("json") {
        Some(json) => Event(json)
        None => raise Failure("event frame missing json")
      }
    Some(String("log")) => Log(string_field(fields, "text"))
    Some(String("warning")) => Log(string_field(fields, "text"))
    Some(String("fatal")) => Fatal(string_field(fields, "error"))
    _ => raise Failure("unknown control frame")
  }
}

///|
fn string_field(fields : Map[String, Json], key : String) -> String {
  match fields.get(key) {
    Some(String(text)) => text
    _ => ""
  }
}

///|
fn object_of(pairs : Array[(String, Json)]) -> Json {
  let fields : Map[String, Json] = Map::new()
  for pair in pairs {
    fields[pair.0] = pair.1
  }
  Json::object(fields)
}

///|
/// Encode one control frame as an NDJSON line (no trailing newline).
pub fn encode_control(frame : ControlFrame) -> String {
  match frame {
    Init(config) =>
      object_of([("type", Json::string("init")), ("config", config)]).stringify()
    Call(id, fn_name, args) =>
      object_of([
        ("type", Json::string("call")),
        ("id", Json::string(id)),
        ("fn", Json::string(fn_name)),
        ("args", Json::array(args.map(fn(text) { Json::string(text) }))),
      ]).stringify()
    Config(config) =>
      object_of([("type", Json::string("config")), ("config", config)]).stringify()
    Ready(status) =>
      object_of([("type", Json::string("ready")), ("status", status)]).stringify()
    Status(status) =>
      object_of([("type", Json::string("status")), ("status", status)]).stringify()
    Result(id, ok, payload) =>
      object_of([
        ("type", Json::string("result")),
        ("id", Json::string(id)),
        ("ok", Json::boolean(ok)),
        (if ok { "data" } else { "error" }, payload),
      ]).stringify()
    Event(json) =>
      object_of([("type", Json::string("event")), ("json", json)]).stringify()
    Log(text) => object_of([("type", Json::string("log")), ("text", Json::string(text))]).stringify()
    Fatal(message) =>
      object_of([("type", Json::string("fatal")), ("error", Json::string(message))]).stringify()
  }
}
