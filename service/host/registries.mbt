// The host-side registries: workspaces (workspaces.json), managed skills,
// the plugin registry (builtin MoonBit plugins + manifest projection),
// provider profiles, and the plugin-market index registry. Wire shapes and
// error codes follow dodobit-desktop's workspace-registry.mjs /
// skill-registry.mjs / plugin-registry.mjs / host.mjs routes.

///|
/// One workspace row (`workspaces.json`).
pub struct Workspace {
  id : String
  path : String
  mut title : String
  session_ids : Array[String]
  created_at : Int64
  mut updated_at : Int64
}

///|
/// The workspace registry (v1 doc shape mirrors the reference).
pub struct WorkspaceRegistry {
  lock : @async.Mutex
  mut default_workspace_id : String
  mut default_disabled : Bool
  workspaces : Map[String, Workspace]
  order : Array[String]
  archived : Map[String, Bool]
  pinned : Array[String]
  mut workspace_seq : Int
  mut updated : Int64
}

///|
pub fn WorkspaceRegistry::new() -> WorkspaceRegistry {
  {
    lock: @async.Mutex::Mutex(),
    default_workspace_id: "",
    default_disabled: false,
    workspaces: Map::new(),
    order: [],
    archived: Map::new(),
    pinned: [],
    workspace_seq: 0,
    updated: 0L,
  }
}

///|
pub fn Service::workspaces_path(self : Service) -> String {
  "\{self.data_dir}/workspaces.json"
}

///|
pub fn Service::workspace_registry(self : Service) -> WorkspaceRegistry {
  match self.workspaces.val {
    Some(registry) => registry
    None => {
      let registry = WorkspaceRegistry::new()
      self.workspaces.val = Some(registry)
      registry
    }
  }
}

///|
/// Load `workspaces.json` (absent → empty registry).
pub async fn WorkspaceRegistry::load(self : WorkspaceRegistry, path : String) -> Unit {
  self.lock.acquire()
  if @fs.exists(path) {
    let doc : Json = try {
      @json.parse(@fs.read_file(path).text() catch {
        _ => ""
      })
    } catch {
      _ => Json::null()
    }
    match doc {
      Object(fields) => {
        match fields.get("defaultWorkspaceId") {
          Some(String(id)) => self.default_workspace_id = id
          _ => ()
        }
        self.default_disabled = fields.get("defaultDisabled") is Some(True)
        match fields.get("workspaces") {
          Some(Object(rows)) =>
            for id, row in rows {
              match row {
                Object(row_fields) => {
                  let session_ids : Array[String] = match row_fields.get("sessionIds") {
                    Some(Array(items)) =>
                      items.filter_map(fn(item) {
                        match item {
                          String(text) => Some(text)
                          _ => None
                        }
                      })
                    _ => []
                  }
                  self.workspaces[id] = {
                    id,
                    path: match row_fields.get("path") {
                      Some(String(p)) => p
                      _ => ""
                    },
                    title: match row_fields.get("title") {
                      Some(String(t)) => t
                      _ => ""
                    },
                    session_ids,
                    created_at: match row_fields.get("createdAt") {
                      Some(Number(n, ..)) => n.to_int64()
                      _ => 0L
                    },
                    updated_at: match row_fields.get("updatedAt") {
                      Some(Number(n, ..)) => n.to_int64()
                      _ => 0L
                    },
                  }
                  self.order.push(id)
                }
                _ => ()
              }
            }
          _ => ()
        }
        match fields.get("archivedSessionIds") {
          Some(Array(items)) =>
            for item in items {
              match item {
                String(id) => self.archived[id] = true
                _ => ()
              }
            }
          _ => ()
        }
        match fields.get("pinnedSessionIds") {
          Some(Array(items)) =>
            for item in items {
              match item {
                String(id) => self.pinned.push(id)
                _ => ()
              }
            }
          _ => ()
        }
      }
      _ => ()
    }
  }
  self.lock.release()
}

///|
pub async fn WorkspaceRegistry::save(self : WorkspaceRegistry, path : String) -> Unit {
  self.lock.acquire()
  let rows : Map[String, Json] = Map::new()
  let order : Array[Json] = []
  for id, workspace in self.workspaces {
    rows[id] = Json::object({
      "id": Json::string(workspace.id),
      "path": Json::string(workspace.path),
      "title": Json::string(workspace.title),
      "sessionIds": Json::array(
        workspace.session_ids.map(fn(s) { Json::string(s) }),
      ),
      "createdAt": Json::number(workspace.created_at.to_double()),
      "updatedAt": Json::number(workspace.updated_at.to_double()),
    })
  }
  for id in self.order {
    order.push(Json::string(id))
  }
  let doc = Json::object({
    "version": Json::number(1.0),
    "defaultWorkspaceId": Json::string(self.default_workspace_id),
    "defaultDisabled": Json::boolean(self.default_disabled),
    "workspaceIds": Json::array(order),
    "workspaces": Json::object(rows),
    "archivedSessionIds": Json::array(
      self.archived.iter().filter(fn(kv) { kv.1 }).map(fn(kv) { Json::string(kv.0) }).collect(),
    ),
    "pinnedSessionIds": Json::array(
      self.pinned.map(fn(s) { Json::string(s) }),
    ),
  })
  let parent = match path.rev_find("/") {
    Some(index) => path.substring(end=index)
    None => "."
  }
  let _ = @fs.mkdir(parent, recursive=true, allow_exist=true) catch {
    _ => ()
  }
  let _ = @fs.write_file(path, doc.stringify()) catch {
    _ => ()
  }
  self.lock.release()
}

///|
/// Create (or idempotently return) the workspace for an absolute path.
pub async fn WorkspaceRegistry::create(
  self : WorkspaceRegistry,
  raw_path : String,
  now_ms : Int64,
) -> Json raise {
  if raw_path == "" {
    raise Failure("workspace/invalid-path")
  }
  let resolved : String = try {
    @fs.realpath(raw_path)
  } catch {
    _ => raise Failure("workspace/invalid-path")
  }
  self.lock.acquire()
  let mut existing : Workspace? = None
  for _, workspace in self.workspaces {
    if workspace.path == resolved {
      existing = Some(workspace)
    }
  }
  let workspace = match existing {
    Some(workspace) => {
      self.lock.release()
      workspace
    }
    None => {
      self.workspace_seq = self.workspace_seq + 1
      let id = "w-\{self.workspace_seq}"
      let fresh : Workspace = {
        id,
        path: resolved,
        title: match resolved.rev_find("/") {
          Some(index) => resolved.substring(start=index + 1)
          None => resolved
        },
        session_ids: [],
        created_at: now_ms,
        updated_at: now_ms,
      }
      self.workspaces[id] = fresh
      self.order.push(id)
      self.lock.release()
      fresh
    }
  }
  workspace_json(workspace, "created", true)
}

///|
/// Attach a session to the workspace whose path equals the session cwd
/// (membership most-recent-first). No-op when no workspace matches.
pub async fn WorkspaceRegistry::attach_session(self : WorkspaceRegistry, session_id : String, cwd : String) -> Unit {
  guard cwd != "" else { return }
  // Workspaces store realpaths; the session cwd arrives as the client sent
  // it, so resolve before comparing (macOS /var → /private/var etc.).
  let cwd : String = try {
    @fs.realpath(cwd)
  } catch {
    _ => return
  }
  self.lock.acquire()
  let mut changed = false
  for _, workspace in self.workspaces {
    if workspace.path == cwd {
      if !(workspace.session_ids.contains(session_id)) {
        workspace.session_ids.insert(0, session_id)
        changed = true
      }
    } else {
      let before = workspace.session_ids.length()
      workspace.session_ids.retain(fn(s) { s != session_id })
      if workspace.session_ids.length() != before {
        changed = true
      }
    }
  }
  self.lock.release()
  if changed {
    self.updated = @async.now()
  }
}

///|
///|
/// Rename with the reference's validation codes.
pub async fn WorkspaceRegistry::rename(self : WorkspaceRegistry, id : String, title : String) -> Json raise {
  self.lock.acquire()
  let workspace = match self.workspaces.get(id) {
    Some(workspace) => workspace
    None => {
      self.lock.release()
      raise Failure("workspace/not-found")
    }
  }
  let trimmed = title.trim().to_string()
  if trimmed == "" {
    self.lock.release()
    raise Failure("workspace/empty-title")
  }
  for _, other in self.workspaces {
    if other.id != id && other.title == trimmed {
      self.lock.release()
      raise Failure("workspace/name-conflict")
    }
  }
  workspace.title = trimmed
  workspace.updated_at = @async.now()
  self.lock.release()
  self.updated = @async.now()
  workspace_json(workspace, "renamed", false)
}

///|
/// Prepend a member session (optionally before another member).
pub async fn WorkspaceRegistry::insert_session(
  self : WorkspaceRegistry,
  id : String,
  session_id : String,
  before_session_id : String,
) -> Json raise {
  self.lock.acquire()
  let workspace = match self.workspaces.get(id) {
    Some(workspace) => workspace
    None => {
      self.lock.release()
      raise Failure("workspace/not-found")
    }
  }
  if !(workspace.session_ids.contains(session_id)) {
    self.lock.release()
    raise Failure("workspace/session-not-in-workspace")
  }
  let before = workspace.session_ids.length()
  workspace.session_ids.retain(fn(s) { s != session_id })
  let mut index = 0
  if before_session_id != "" {
    for i, member in workspace.session_ids {
      if member == before_session_id {
        index = i
        break
      }
    }
  }
  workspace.session_ids.insert(index, session_id)
  workspace.updated_at = @async.now()
  let _ = before
  self.lock.release()
  self.updated = @async.now()
  workspace_json(workspace, "inserted", false)
}

///|
/// Reorder: move `id` before `before_id` in the display order (empty
/// before_id = move to front... the reference moves to the END when absent).
pub async fn WorkspaceRegistry::reorder(self : WorkspaceRegistry, id : String, before_id : String) -> Json raise {
  self.lock.acquire()
  if !(self.workspaces.contains(id)) {
    self.lock.release()
    raise Failure("workspace/not-found")
  }
  self.order.retain(fn(s) { s != id })
  let mut index = self.order.length()
  if before_id != "" {
    for i, member in self.order {
      if member == before_id {
        index = i
        break
      }
    }
  }
  self.order.insert(index, id)
  self.lock.release()
  self.updated = @async.now()
  ok_workspace_reply("ordered")
}

///|
fn ok_workspace_reply(action : String) -> Json {
  let fields : Map[String, Json] = Map::new()
  let _ = fields.set("action", Json::string(action))
  Json::object(fields)
}

///|
pub async fn WorkspaceRegistry::remove(self : WorkspaceRegistry, id : String) -> Json raise {
  self.lock.acquire()
  if !(self.workspaces.contains(id)) {
    self.lock.release()
    raise Failure("workspace/not-found")
  }
  let _ = self.workspaces.remove(id)
  self.order.retain(fn(s) { s != id })
  if self.default_workspace_id == id {
    self.default_workspace_id = ""
    self.default_disabled = true
  }
  self.lock.release()
  self.updated = @async.now()
  let fields : Map[String, Json] = Map::new()
  let _ = fields.set("deleted", Json::boolean(true))
  Json::object(fields)
}

///|
/// The listing shape the SDK asserts: workspaces + archive/pin accounts.
pub async fn WorkspaceRegistry::snapshot(self : WorkspaceRegistry, session_rows : Json) -> Json {
  self.lock.acquire()
  let list : Array[Json] = []
  for id in self.order {
    match self.workspaces.get(id) {
      Some(workspace) =>
        list.push(
          Json::object({
            "id": Json::string(workspace.id),
            "path": Json::string(workspace.path),
            "title": Json::string(workspace.title),
            "sessionIds": Json::array(
              workspace.session_ids.map(fn(s) { Json::string(s) }),
            ),
            "createdAt": Json::number(workspace.created_at.to_double()),
            "updatedAt": Json::number(workspace.updated_at.to_double()),
          }),
        )
      None => ()
    }
  }
  self.lock.release()
  Json::object({
    "workspaces": Json::array(list),
    "archivedSessionIds": Json::array(
      self.archived.iter().filter(fn(kv) { kv.1 }).map(fn(kv) { Json::string(kv.0) }).collect(),
    ),
    "pinnedSessionIds": Json::array(self.pinned.map(fn(s) { Json::string(s) })),
    "defaultDisabled": Json::boolean(self.default_disabled),
    "sessions": session_rows,
  })
}

///|
/// Ledger ops: archive/unarchive/pin/unpin with the reference's rules
/// (pin-on-archived refused; archiving drops the pin).
pub async fn WorkspaceRegistry::ledger(self : WorkspaceRegistry, session_id : String, op : String) -> Json raise {
  self.lock.acquire()
  let refused : String? = match op {
    "archive" => {
      self.archived[session_id] = true
      let had_pin = self.pinned.contains(session_id)
      self.pinned.retain(fn(s) { s != session_id })
      None
    }
    "unarchive" => {
      let _ = self.archived.remove(session_id)
      None
    }
    "pin" =>
      if self.archived.get(session_id).unwrap_or(false) {
        Some("workspace/session-archived")
      } else {
        self.pinned.retain(fn(s) { s != session_id })
        self.pinned.insert(0, session_id)
        None
      }
    "unpin" => {
      self.pinned.retain(fn(s) { s != session_id })
      None
    }
    _ => Some("unknown ledger op")
  }
  self.lock.release()
  match refused {
    Some(code) => raise Failure(code)
    None => {
      self.updated = @async.now()
      let fields : Map[String, Json] = Map::new()
      let _ = fields.set("session", Json::string(session_id))
      let _ = fields.set("op", Json::string(op))
      Json::object(fields)
    }
  }
}

///|
fn workspace_json(workspace : Workspace, action : String, created : Bool) -> Json {
  Json::object({
    "workspace": Json::object({
      "id": Json::string(workspace.id),
      "path": Json::string(workspace.path),
      "title": Json::string(workspace.title),
      "sessionIds": Json::array(
        workspace.session_ids.map(fn(s) { Json::string(s) }),
      ),
      "createdAt": Json::number(workspace.created_at.to_double()),
      "updatedAt": Json::number(workspace.updated_at.to_double()),
    }),
    "action": Json::string(action),
    "created": Json::boolean(created),
  })
}
