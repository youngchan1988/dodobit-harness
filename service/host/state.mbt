// The host service state: data directory layout, runtime config, the worker
// bridge, the event bus (WS hub fan-out), the decision registry, and the
// session-file store the seam serves.

///|
/// Broadcast hub for harness emit payloads: every subscriber gets one
/// unbounded queue of frames (the WS connections). Publish is async because
/// queue puts are.
pub struct EventBus {
  lock : @async.Mutex
  subs : Array[@async.Queue[Json]]
}

///|
pub fn EventBus::new() -> EventBus {
  { lock: @async.Mutex::Mutex(), subs: [] }
}

///|
pub fn EventBus::subscribe(self : EventBus) -> @async.Queue[Json] {
  let queue : @async.Queue[Json] = @async.Queue::Queue(kind=@aqueue.Unbounded)
  self.subs.push(queue)
  queue
}

///|
pub fn EventBus::unsubscribe(self : EventBus, queue : @async.Queue[Json]) -> Unit {
  let mut index = -1
  for i in 0..<self.subs.length() {
    if physical_equal(self.subs[i], queue) {
      index = i
    }
  }
  if index >= 0 {
    self.subs.remove(index) |> ignore
    queue.close() catch {
      _ => ()
    }
  }
}

///|
pub async fn EventBus::publish(self : EventBus, json : Json) -> Unit {
  self.lock.acquire()
  let snapshot = self.subs.copy()
  self.lock.release()
  for queue in snapshot {
    queue.put(json) catch {
      _ => ()
    }
  }
}

///|
/// One pending decision (approval gate / user questions): the worker parked
/// inside `decision_request`; the WS `decision-request` frame went out; the
/// HTTP route delivers the answer into this queue.
pub struct PendingDecision {
  id : String
  kind : String
  session_id : String
  body : Json
  answers : @async.Queue[Json]
}

///|
/// The whole host service. Everything mutable is guarded either by the
/// async mutexes above or by the single-threaded event loop discipline
/// (each mutation site is one async task).
pub struct Service {
  data_dir : String
  worker_path : String
  seam_port : Ref[Int]
  config : Ref[Json]
  worker : Ref[Worker?]
  bus : EventBus
  decisions : Map[String, PendingDecision]
  delivered : Map[String, Bool]
  mut decision_seq : Int
  /// Session ids with a pending cancel (checked by the LLM dispatch, and by
  /// the mock right before answering — the JS SAB flag semantics).
  cancelled : Map[String, Bool]
  /// The session whose turn is currently running; LLM seam requests and
  /// approval decisions attach to it (the JS worker's currentSessionId).
  mut busy_session : String
  /// Read-before-write observation policy: absolute path → content sha256
  /// at the last read/write/edit.
  observed : Map[String, String]
  /// Background job registry (job-N → live process).
  jobs : Map[String, Job]
  mut job_seq : Int
  /// The root task group (jobs spawn into it).
  group : Ref[@async.TaskGroup[Unit]?]
  /// One turn in flight (the JS host's busy gate for restart).
  mut turn_busy : Bool
  mut receipt_seq : Int
  mut boot_ms : Int64
  /// Session cwd registry for the composer's file-reference walk (the JS
  /// host tracks cwd per session the same way).
  session_cwds : Map[String, String]
  /// Upload receipts: receiptId → the stored attachment ref (parts resolve
  /// against this before the ABI call).
  receipts : Map[String, Json]
  /// Workspace registry (lazily built, loaded at boot).
  workspaces : Ref[WorkspaceRegistry?]
  /// Provider profiles (config.providers) + the active route marker.
  providers : Ref[Json]
  mut active_provider : String
  /// Plugin market index urls (config.pluginMarketIndexes).
  market_indexes : Ref[Array[String]]
  /// MCP server registry (lazily built).
  mcp : Ref[McpRegistry?]
}

///|
pub fn Service::new(data_dir : String, worker_path : String) -> Service {
  {
    data_dir,
    worker_path,
    seam_port: Ref(0),
    config: Ref(
      Json::object({
        "mode": Json::string("mock"),
        "provider": Json::string("mock"),
        "model": Json::string("mock-chat"),
        "baseUrl": Json::string(""),
        "apiKey": Json::string(""),
        "compactionThreshold": Json::number(300000.0),
      }),
    ),
    worker: Ref(None),
    bus: EventBus::new(),
    decisions: Map::new(),
    delivered: Map::new(),
    decision_seq: 0,
    cancelled: Map::new(),
    busy_session: "",
    observed: Map::new(),
    jobs: Map::new(),
    job_seq: 0,
    group: Ref(None),
    turn_busy: false,
    receipt_seq: 0,
    boot_ms: 0L,
    session_cwds: Map::new(),
    receipts: Map::new(),
    workspaces: Ref(None),
    providers: Ref(Json::object(Map::new())),
    active_provider: "",
    market_indexes: Ref([]),
    mcp: Ref(None),
  }
}

///|
pub fn Service::sessions_dir(self : Service) -> String {
  "\{self.data_dir}/sessions"
}

///|
pub fn Service::session_file(self : Service, id : String) -> String {
  "\{self.sessions_dir()}/\{id}.jsonl"
}

///|
pub fn Service::skills_dir(self : Service) -> String {
  "\{self.data_dir}/skills"
}

///|
/// The init config the worker's `abi_init` receives: the runtime config's
/// provider/model/threshold plus the plugin + MCP runtime manifests (empty
/// until the registries land; both pre-assembled host-side).
pub fn Service::init_config(self : Service) -> Json {
  let runtime = self.config.val
  let fields : Map[String, Json] = match runtime {
    Object(entries) => entries
    _ => Map::new()
  }
  let out : Map[String, Json] = Map::new()
  out["provider"] = fields.get("provider").unwrap_or(Json::string("mock"))
  out["model"] = fields.get("model").unwrap_or(Json::string("mock-chat"))
  out["compactionThreshold"] = fields
    .get("compactionThreshold")
    .unwrap_or(Json::number(300000.0))
  out["plugins"] = Json::array([])
  out["mcp"] = Json::array([])
  Json::object(out)
}

///|
/// Load config.json when present, merging into the runtime defaults.
pub async fn Service::load_config_from_disk(self : Service) -> Unit {
  let path = self.config_path()
  if !@fs.exists(path) {
    return
  }
  let doc : Json = try {
    @json.parse(@fs.read_file(path).text() catch {
      _ => ""
    })
  } catch {
    _ => return
  }
  let merged : Map[String, Json] = match self.config.val {
    Object(entries) => entries
    _ => Map::new()
  }
  match doc {
    Object(entries) =>
      for key, value in entries {
        let _ = merged.set(key, value)
      }
    _ => ()
  }
  self.config.val = Json::object(merged)
  match doc {
    Object(entries) => {
      match entries.get("providers") {
        Some(value) => self.providers.val = value
        None => ()
      }
      match entries.get("activeProvider") {
        Some(String(route)) => self.active_provider = route
        _ => ()
      }
      match entries.get("pluginMarketIndexes") {
        Some(Array(items)) => {
          let urls : Array[String] = items.filter_map(fn(item) {
            match item {
              String(text) => Some(text)
              _ => None
            }
          })
          self.market_indexes.val = urls
        }
        _ => ()
      }
    }
    _ => ()
  }
}

///|
/// Session-file store: read ("" = missing), write, append, list, remove.
/// All under `<dataDir>/sessions/<id>.jsonl` (line 1 header, one event row
/// per line).

///|
pub async fn Service::session_read(self : Service, id : String) -> String {
  let path = self.session_file(id)
  if @fs.exists(path) {
    let data = @fs.read_file(path)
    let text : String = try {
      data.text()
    } catch {
      _ => ""
    }
    text
  } else {
    ""
  }
}

///|
pub async fn Service::session_write(self : Service, id : String, content : String) -> Unit {
  let _ = @fs.mkdir(self.sessions_dir(), recursive=true, allow_exist=true)
  @fs.write_file(self.session_file(id), content)
}

///|
pub async fn Service::session_append(self : Service, id : String, content : String) -> Unit {
  let path = self.session_file(id)
  if @fs.exists(path) {
    // append=true still honors the default truncate-on-open create mode;
    // OpenOrCreate keeps the existing bytes (the JSONL log).
    @fs.write_file(path, content, append=true, create_mode=OpenOrCreate)
  } else {
    self.session_write(id, content)
  }
}

///|
pub async fn Service::session_remove(self : Service, id : String) -> Unit {
  @fs.remove(self.session_file(id), allow_missing=true)
}

///|
pub async fn Service::session_list(self : Service) -> Array[String] {
  if !@fs.exists(self.sessions_dir()) {
    return []
  }
  let names = @fs.readdir(self.sessions_dir(), include_hidden=false)
  let ids : Array[String] = []
  for name in names {
    if name.has_suffix(".jsonl") {
      ids.push(name.substring(end=name.length() - 6))
    }
  }
  ids
}
