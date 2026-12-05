// Route arms for the registries: workspaces, managed skills, plugins,
// MCP, providers + endpoint probe, plugin market. Called from the main
// dispatcher's fallback so each keeps a readable match.

///|
async fn route_registries(
  service : Service,
  verb : String,
  segments : Array[String],
  query : Map[String, String],
  body : &@io.Reader,
) -> HttpReply? raise {
  match (verb, segments) {
    // --- workspaces ---------------------------------------------------------
    ("GET", ["api", "workspaces"]) => {
      let registry = service.workspace_registry()
      let sessions = abi_data(service, "", "abi_list_sessions", [""])
      Some(ok_reply(registry.snapshot(sessions)))
    }
    ("POST", ["api", "workspaces"]) => {
      let payload = read_json_body(body)
      let created = service.workspace_registry().create(
        json_string(payload, "path"),
        @async.now(),
      )
      notify_changed(service)
      Some(ok_reply(created))
    }
    ("POST", ["api", "workspaces", "initialize-default"]) =>
      Some(ok_reply(initialize_default_workspace(service)))
    ("POST", ["api", "workspaces", "reorder"]) => {
      let payload = read_json_body(body)
      let reply = service.workspace_registry().reorder(
        json_string(payload, "id"),
        json_string(payload, "beforeId"),
      )
      notify_changed(service)
      Some(ok_reply(reply))
    }
    ("POST", ["api", "workspaces", workspace_id, "rename"]) => {
      let payload = read_json_body(body)
      let reply = service.workspace_registry().rename(
        workspace_id,
        json_string(payload, "title"),
      )
      notify_changed(service)
      Some(ok_reply(reply))
    }
    ("POST", ["api", "workspaces", workspace_id, "insert-session"]) => {
      let payload = read_json_body(body)
      let reply = service.workspace_registry().insert_session(
        workspace_id,
        json_string(payload, "sessionId"),
        json_string(payload, "beforeSessionId"),
      )
      notify_changed(service)
      Some(ok_reply(reply))
    }
    ("DELETE", ["api", "workspaces", workspace_id]) => {
      let reply = service.workspace_registry().remove(workspace_id)
      notify_changed(service)
      Some(ok_reply(reply))
    }
    ("POST", ["api", "sessions", session_id, op]) =>
      if op == "archive" || op == "unarchive" || op == "pin" || op == "unpin" {
        let reply = service.workspace_registry().ledger(session_id, op)
        notify_changed(service)
        Some(ok_reply(reply))
      } else {
        None
      }
    // --- managed skills -----------------------------------------------------
    ("GET", ["api", "skills", "manage"]) =>
      Some(ok_reply(managed_skills_listing(service)))
    ("POST", ["api", "skills", "manage"]) => {
      let payload = read_json_body(body)
      Some(ok_reply(create_skill(service, payload)))
    }
    ("POST", ["api", "skills", "manage", "import"]) => {
      let payload = read_json_body(body)
      Some(ok_reply(import_skill(service, json_string(payload, "path"))))
    }
    ("DELETE", ["api", "skills", "manage", name]) => {
      Some(ok_reply(delete_skill(service, name)))
    }
    // --- plugins ------------------------------------------------------------
    ("GET", ["api", "plugins"]) => Some(ok_reply(plugins_bundles(service)))
    ("GET", ["api", "plugins", "versions"]) =>
      Some(ok_reply(Json::object({ "versions": Json::array([]) })))
    ("GET", ["api", "plugins", "install", request_id]) =>
      Some(
        ok_reply(
          Json::object({
            "requestId": Json::string(request_id),
            "status": Json::string("done"),
            "result": Json::null(),
          }),
        ),
      )
    ("POST", ["api", "plugins", "install", "cancel"]) =>
      Some(
        ok_reply(
          Json::object({ "status": Json::string("not-running") }),
        ),
      )
    ("POST", ["api", "plugins", name, "enable"]) =>
      Some(ok_reply(set_plugin_enabled(service, name, true)))
    ("POST", ["api", "plugins", name, "disable"]) =>
      Some(ok_reply(set_plugin_enabled(service, name, false)))
    ("GET", ["api", "plugins", name, "detail"]) =>
      Some(ok_reply(plugin_detail(service, name)))
    ("DELETE", ["api", "plugins", name]) => Some(ok_reply(remove_plugin(service, name)))
    // --- MCP ----------------------------------------------------------------
    ("GET", ["api", "mcp"]) => Some(ok_reply(mcp_snapshot(service)))
    ("POST", ["api", "mcp"]) => {
      let payload = read_json_body(body)
      Some(ok_reply(mcp_add(service, payload)))
    }
    ("POST", ["api", "mcp", name, "reconnect"]) =>
      Some(ok_reply(mcp_reconnect(service, name)))
    ("DELETE", ["api", "mcp", name]) => Some(ok_reply(mcp_remove(service, name)))
    // --- plugin market --------------------------------------------------------
    ("GET", ["api", "plugin-market", "indexes"]) =>
      Some(ok_reply(market_indexes(service)))
    ("POST", ["api", "plugin-market", "indexes"]) => {
      let payload = read_json_body(body)
      Some(ok_reply(set_market_indexes(service, payload)))
    }
    ("POST", ["api", "plugin-market", "search"]) => {
      let payload = read_json_body(body)
      Some(ok_reply(market_search(service, payload)))
    }
    ("GET", ["api", "plugin-market", "detail"]) =>
      Some(ok_reply(market_detail(service, query)))
    // --- providers ------------------------------------------------------------
    ("GET", ["api", "providers"]) => Some(ok_reply(providers_snapshot(service)))
    ("PUT", ["api", "providers"]) => {
      let payload = read_json_body(body)
      Some(ok_reply(providers_update(service, payload)))
    }
    ("POST", ["api", "providers", "activate"]) => {
      let payload = read_json_body(body)
      Some(ok_reply(providers_activate(service, payload)))
    }
    ("GET", ["api", "endpoint", "models"]) => Some(endpoint_models(service, query))
    _ => None
  }
}

///|
async fn notify_changed(service : Service) -> Unit {
  service.bus.publish(Json::object({ "type": Json::string("workspaces-changed") }))
}

///|
/// The reference's initialize-default: create `~/Documents/dodobit-harness/
/// default-workspace` (or report disabled) — only meaningful on a fresh
/// install; once history exists it is a no-op.
async fn initialize_default_workspace(service : Service) -> Json raise {
  let home = @env.get_env_var("HOME").unwrap_or("~")
  let path = "\{home}/Documents/dodobit-harness/default-workspace"
  let sessions = abi_data(service, "", "abi_list_sessions", [""])
  let has_history = match sessions {
    Array(items) => items.length() > 0
    _ => false
  }
  if has_history {
    let fields : Map[String, Json] = Map::new()
    let _ = fields.set("disabled", Json::boolean(true))
    return Json::object(fields)
  }
  let registry = service.workspace_registry()
  let created = registry.create(path, @async.now())
  let fresh_id = match created {
    Object(fields) =>
      match fields.get("workspace") {
        Some(workspace_row) =>
          match workspace_row {
            Object(row) =>
              match row.get("id") {
                Some(String(id)) => id
                _ => ""
              }
            _ => ""
          }
        _ => ""
      }
    _ => ""
  }
  let _ = registry.rename(fresh_id, "default-workspace")
  let _ = @fs.mkdir(path, recursive=true, allow_exist=true)
  created
}

///|
/// The managed-skills listing: writable root + read-only user roots, each
/// skill's frontmatter summarized (skill-registry.mjs mirror walk).
async fn managed_skills_listing(service : Service) -> Json {
  let home = @env.get_env_var("HOME").unwrap_or("")
  let roots : Array[Json] = [
    Json::object({
      "path": Json::string(service.skills_dir()),
      "source": Json::string("custom"),
      "rank": Json::number(300.0),
      "writable": Json::boolean(true),
    }),
    Json::object({
      "path": Json::string("\{home}/.dsh/skills"),
      "source": Json::string("user"),
      "rank": Json::number(400.0),
      "writable": Json::boolean(false),
    }),
    Json::object({
      "path": Json::string("\{home}/.agents/skills"),
      "source": Json::string("user"),
      "rank": Json::number(500.0),
      "writable": Json::boolean(false),
    }),
  ]
  let skills : Array[Json] = []
  for root in roots {
    let path = match root {
      Object(fields) =>
        match fields.get("path") {
          Some(String(p)) => p
          _ => ""
        }
      _ => ""
    }
    let writable = match root {
      Object(fields) => fields.get("writable") is Some(True)
      _ => false
    }
    let source = match root {
      Object(fields) =>
        match fields.get("source") {
          Some(String(s)) => s
          _ => "custom"
        }
      _ => "custom"
    }
    let rank = match root {
      Object(fields) =>
        match fields.get("rank") {
          Some(Number(n, ..)) => n
          _ => 400.0
        }
      _ => 400.0
    }
    let names : Array[String] = try {
      @fs.readdir(path)
    } catch {
      _ => []
    }
    for name in names {
      if name.has_prefix(".") {
        continue
      }
      let skill_file = "\{path}/\{name}/SKILL.md"
      let text : String = try {
        @fs.read_file(skill_file).text()
      } catch {
        _ => continue
      }
      let front = skill_frontmatter(text)
      skills.push(
        Json::object({
          "name": Json::string(name),
          "description": Json::string(front.description),
          "whenToUse": match front.when_to_use {
            Some(value) => Json::string(value)
            None => Json::null()
          },
          "modelInvocable": Json::boolean(front.model_invocable),
          "userInvocable": Json::boolean(front.user_invocable),
          "source": Json::string(source),
          "rank": Json::number(rank),
          "writable": Json::boolean(writable),
          "dir": Json::string("\{path}/\{name}"),
          "path": Json::string(skill_file),
          "valid": Json::boolean(true),
        }),
      )
    }
  }
  Json::object({ "roots": Json::array(roots), "skills": Json::array(skills) })
}

///|
priv struct SkillFront {
  mut description : String
  mut when_to_use : String?
  mut model_invocable : Bool
  mut user_invocable : Bool
}

///|
/// The flat frontmatter subset the reference parses (first-colon split,
/// trimmed, quotes stripped).
fn skill_frontmatter(text : String) -> SkillFront {
  let front : SkillFront = {
    description: "",
    when_to_use: None,
    model_invocable: true,
    user_invocable: true,
  }
  let lines = text.split("\n")
  let mut in_front = false
  let mut done = false
  for line_view in lines {
    let line = line_view.trim().to_string()
    if !in_front {
      if line == "---" {
        in_front = true
      }
      continue
    }
    if line == "---" {
      done = true
      break
    }
    match line.split_once(":") {
      Some(pair) => {
        let key = pair.0.trim().to_string()
        let value = pair.1.trim().to_string()
        let unquoted = if value.length() >= 2 && value.has_prefix("\"") && value.has_suffix("\"") {
          value.substring(start=1, end=value.length() - 1)
        } else {
          value
        }
        match key {
          "description" => front.description = unquoted
          "when-to-use" => front.when_to_use = Some(unquoted)
          "disable-model-invocation" =>
            front.model_invocable = unquoted != "true"
          "user-invocable" => front.user_invocable = unquoted != "false"
          _ => ()
        }
      }
      None => ()
    }
  }
  let _ = done
  front
}

///|
/// createSkill: write `<skills>/name/SKILL.md` in the writable root.
async fn create_skill(service : Service, payload : Json) -> Json raise {
  let name = json_string(payload, "name")
  let description = json_string(payload, "description")
  if name == "" || description == "" {
    raise Failure("name and description are required")
  }
  if !valid_skill_name(name) {
    raise Failure("invalid skill name")
  }
  let dir = "\{service.skills_dir()}/\{name}"
  if @fs.exists(dir) {
    raise Failure("skill already exists: \{name}")
  }
  let _ = @fs.mkdir(dir, recursive=true, allow_exist=true)
  let body = json_string(payload, "body")
  let when_to_use = json_string(payload, "whenToUse")
  let mut content = "---\nname: \{name}\ndescription: \"\{description}\"\n"
  if when_to_use != "" {
    content = "\{content}when-to-use: \"\{when_to_use}\"\n"
  }
  content = "\{content}---\n\n\{body}"
  @fs.write_file("\{dir}/SKILL.md", content)
  Json::object({
    "name": Json::string(name),
    "dir": Json::string(dir),
  })
}

///|
fn valid_skill_name(name : String) -> Bool {
  // ^[a-z0-9]+(?:-[a-z0-9]+)*$
  let mut ok = name.length() > 0
  let mut prev_dash = true
  for ch in name {
    let is_lower = ch >= 'a' && ch <= 'z'
    let is_digit = ch >= '0' && ch <= '9'
    if ch == '-' {
      if prev_dash {
        ok = false
      }
      prev_dash = true
    } else if is_lower || is_digit {
      prev_dash = false
    } else {
      ok = false
    }
  }
  ok && !prev_dash
}

///|
/// importSkill: copy an existing skill directory into the writable root.
async fn import_skill(service : Service, source : String) -> Json raise {
  let skill_file = "\{source}/SKILL.md"
  if !@fs.exists(skill_file) {
    raise Failure("not a skill directory: \{source}")
  }
  let name = match source.rev_find("/") {
    Some(index) => source.substring(start=index + 1)
    None => source
  }
  if name == "" || !valid_skill_name(name) {
    raise Failure("invalid skill name: \{name}")
  }
  let dir = "\{service.skills_dir()}/\{name}"
  if @fs.exists(dir) {
    raise Failure("skill already exists: \{name}")
  }
  let _ = @fs.mkdir(dir, recursive=true, allow_exist=true)
  let text : String = try {
    @fs.read_file(skill_file).text()
  } catch {
    _ => ""
  }
  @fs.write_file("\{dir}/SKILL.md", text)
  Json::object({ "name": Json::string(name), "dir": Json::string(dir) })
}

///|
async fn delete_skill(service : Service, name : String) -> Json raise {
  let dir = "\{service.skills_dir()}/\{name}"
  if !@fs.exists(dir) {
    raise Failure("no such skill: \{name}")
  }
  @fs.rmdir(dir, recursive=true, allow_missing=false)
  Json::object({ "removed": Json::boolean(true) })
}

///|
/// The plugin registry: builtin MoonBit plugins (handlers live in the
/// worker's statically-linked registry) projected with the reference's
/// bundle fields. External (npm-domain) install/update is a documented
/// deviation: those routes refuse with the reference's error codes.
fn plugins_bundles(service : Service) -> Json {
  let _ = service
  let bundles : Array[Json] = builtin_bundles()
  Json::array(bundles)
}

///|
fn builtin_bundles() -> Array[Json] {
  let time_tool : Json = Json::object({
    "entryId": Json::string("dodobit-time#tool:get-time"),
    "kind": Json::string("tool"),
    "title": Json::string("get_current_time"),
    "description": Json::string("Returns the current time (local, ISO, and UTC offset)."),
    "disabled": Json::boolean(false),
  })
  let rows : Array[Json] = [time_tool]
  [
    Json::object({
      "name": Json::string("dodobit-time"),
      "group": Json::string("bundles"),
      "official": Json::boolean(true),
      "availability": Json::string("installation"),
      "version": Json::string("1.0.0"),
      "description": Json::string("Builtin time tools (MoonBit handler)."),
      "title": Json::string("dodobit-time"),
      "listedByDefault": Json::boolean(true),
      "enabled": Json::boolean(false),
      "installed": Json::boolean(false),
      "source": Json::string("builtin"),
      "optional": Json::boolean(true),
      "removable": Json::boolean(false),
      "updatable": Json::boolean(false),
      "readOnlyReason": Json::string("builtin"),
      "rows": Json::array(rows),
      "overrides": Json::object(Map::new()),
    }),
  ]
}

///|
async fn set_plugin_enabled(service : Service, name : String, enabled : Bool) -> Json raise {
  let _ = service
  let _ = name
  let _ = enabled
  // Builtins toggle in-process; external bundles are not installed by the
  // native service yet (deviation) — so there is nothing to flip.
  let fields : Map[String, Json] = Map::new()
  let _ = fields.set("changed", Json::boolean(false))
  let _ = fields.set("application", Json::string("restart-required"))
  let _ = fields.set("restartReason", Json::string("no-hmr"))
  let _ = fields.set("enabled", Json::boolean(enabled))
  Json::object(fields)
}

///|
fn plugin_detail(service : Service, name : String) -> Json {
  let _ = service
  let _ = name
  Json::object({
    "status": Json::string("none"),
  })
}

///|
async fn remove_plugin(service : Service, name : String) -> Json raise {
  let _ = service
  let _ = name
  raise Failure("plugin/not-removable")
}
