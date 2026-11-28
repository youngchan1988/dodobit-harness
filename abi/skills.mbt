// Skills: the filesystem-backed skill catalog. The registry, the discovery
// provider, and the `skill` tool are already ported (skill/, tool-skill/);
// this file mounts them against the host seams: the root list comes from the
// host (its data dir + the user's skill homes) and `SkillFs` reads through
// `skill_list_dir`/`skill_read_text` ops.
//
// Deviations from the reference: roots are fixed at mount time (no per-project
// cwd discovery — the working-directory service is not wired), and there is no
// watcher (the catalog refreshes on every registry read).

///|
fn skill_host_exec(io : HostIo, fields : Map[String, Json]) -> Json raise {
  let raw = (io.exec)(Json::object(fields).stringify())
  match @json.parse(raw) {
    Object(entries) =>
      match entries.get("ok") {
        Some(True) =>
          match entries.get("data") {
            Some(data) => data
            _ => fail("skill op response missing data")
          }
        _ =>
          match entries.get("error") {
            Some(String(message)) => fail(message)
            _ => fail("skill op response failed")
          }
      }
    _ => fail("skill op response is not an object")
  }
}

///|
fn skill_entry_kind(name : String) -> @skill.SkillEntryKind {
  match name {
    "directory" => @skill.Directory
    "file" => @skill.File
    _ => @skill.Other
  }
}

///|
/// Mount the skill registry provider and the `skill` tool. Called once from
/// host_build; the registry itself is built there (it needs ctx).
fn mount_skills(state : HostState) -> Unit raise {
  let roots_fields : Map[String, Json] = Map::new()
  roots_fields["op"] = Json::string("skill_roots")
  let roots_data = skill_host_exec(state.io, roots_fields)
  let roots : Array[@skill.SkillRoot] = match field(roots_data, "roots") {
    Some(Array(items)) => {
      let collected : Array[@skill.SkillRoot] = []
      for item in items {
        let path = field_string(item, "path").unwrap_or("")
        if path == "" {
          continue
        }
        collected.push({
          path,
          source: field_string(item, "source").unwrap_or("custom"),
          rank: match field(item, "rank") {
            Some(Number(n, ..)) => n
            _ => 400.0
          },
          skip_system: false,
        })
      }
      collected
    }
    _ => []
  }
  let fs : @skill.SkillFs = {
    list_dir: fn(path) {
      if path == "" {
        return Ok([])
      }
      let fields : Map[String, Json] = Map::new()
      fields["op"] = Json::string("skill_list_dir")
      fields["path"] = Json::string(path)
      let data = skill_host_exec(state.io, fields) catch {
        error => return Err("skill list failed: \{@llm.error_chain(error)}")
      }
      let entries : Array[@skill.SkillRootEntry] = match
        field(data, "entries") {
        Some(Array(items)) => {
          let collected : Array[@skill.SkillRootEntry] = []
          for item in items {
            let name = field_string(item, "name").unwrap_or("")
            let entry_path = field_string(item, "path").unwrap_or("")
            if name == "" || entry_path == "" {
              continue
            }
            collected.push({
              name,
              entry_type: skill_entry_kind(
                field_string(item, "entryType").unwrap_or("other"),
              ),
              path: entry_path,
            })
          }
          collected
        }
        _ => []
      }
      Ok(entries)
    },
    read_text: fn(path) {
      if path == "" {
        return Ok(None)
      }
      let fields : Map[String, Json] = Map::new()
      fields["op"] = Json::string("skill_read_text")
      fields["path"] = Json::string(path)
      let data = skill_host_exec(state.io, fields) catch {
        error => return Err("skill read failed: \{@llm.error_chain(error)}")
      }
      Ok(field_string(data, "text"))
    },
  }
  let _ = state.skills.register_provider(
    state.ctx,
    @skill.filesystem_provider(fs, roots, warn=fn(message) {
      emit_warning(state.io, message)
    }),
  )
  let _ = match state.tools.register(@tool_skill.skill_tool(state.skills)) {
    Ok(_) => ()
    Err(error) => fail("skill tool register failed: \{error}")
  }
}
