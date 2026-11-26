// The session-persistence backend: one JSONL file per session under the
// host's `sessions/` directory. Line 1 is the stored header (see
// `header_line_to_json`); every following line is one event row in the
// `session::event_to_json` wire shape, so `session::event_from_json` reads it
// straight back. All file IO crosses the host imports in `host.mbt`.
//
// Mounted as the `sessionPersistence` cordis service, which the loop reads
// through `AgentLoopDeps.persistence` — the same mounting shape
// `agent-loop/loop_support_test.mbt` uses.

///|
fn header_line_to_json(
  header : @session.SessionHeader,
  inherited_event_count : Int,
) -> Json {
  let fields : Map[String, Json] = Map::new()
  fields["version"] = Json::number(header.version.to_double())
  fields["id"] = Json::string(header.id.value)
  fields["createdAt"] = Json::number(header.created_at.to_double())
  match header.cwd {
    Some(cwd) => fields["cwd"] = Json::string(cwd)
    None => ()
  }
  match header.parent_session {
    Some(parent) => fields["parentSession"] = Json::string(parent.value)
    None => ()
  }
  // The canonical record name (`session_format`'s header wire): a restored
  // subagent must keep the origin the interaction services gate on, otherwise
  // a restart would silently turn it into a root caller.
  match header.origin {
    Some(@session.Subagent) => fields["origin"] = Json::string("subagent")
    None => ()
  }
  if header.is_seeded {
    fields["isSeeded"] = Json::boolean(true)
  }
  match header.agent_preset {
    Some(preset) => fields["agentPreset"] = Json::string(preset)
    None => ()
  }
  match header.delegation_depth {
    Some(depth) => fields["delegationDepth"] = Json::number(depth.to_double())
    None => ()
  }
  fields["inheritedEventCount"] = Json::number(
    inherited_event_count.to_double(),
  )
  Json::object(fields)
}

///|
struct StoredHeader {
  header : @session.SessionHeader
  inherited_event_count : Int
}

///|
fn stored_header_from_line(line : String) -> StoredHeader raise {
  let value = @json.parse(line)
  let fields : Map[String, Json] = match value {
    Object(fields) => fields
    _ => fail("stored header is not an object")
  }
  let version = match fields.get("version") {
    Some(Number(n, ..)) => n.to_int()
    _ => fail("stored header missing version")
  }
  let id = field_string(value, "id").unwrap_or("")
  let created_at = match fields.get("createdAt") {
    Some(Number(n, ..)) => n.to_int64()
    _ => Int64::from_int(0)
  }
  let inherited = match fields.get("inheritedEventCount") {
    Some(Number(n, ..)) => n.to_int()
    _ => 0
  }
  {
    header: {
      version,
      id: @session.session_id(id),
      created_at,
      cwd: field_string(value, "cwd"),
      parent_session: match field_string(value, "parentSession") {
        Some(parent) => Some(@session.session_id(parent))
        None => None
      },
      is_seeded: fields.get("isSeeded") is Some(True),
      origin: match field_string(value, "origin") {
        Some("subagent") => Some(@session.Subagent)
        _ => None
      },
      delegation_depth: match fields.get("delegationDepth") {
        Some(Number(n)) => Some(n.to_int())
        _ => None
      },
      agent_preset: field_string(value, "agentPreset"),
    },
    inherited_event_count: inherited,
  }
}

///|
/// Build the read/write handle for one stored session. `read` re-parses the
/// whole file each call (the logs are small at desktop scale); `append` adds
/// one line per event; flush/close are no-ops because every host write is
/// synchronous.
fn session_handle(
  io : HostIo,
  id : String,
  header : @session.SessionHeader,
  inherited_event_count : @session.SessionLogOffset,
  access : @agent_loop.SessionAccess,
) -> @agent_loop.SessionHandle raise {
  @agent_loop.SessionHandle::new(
    id=@session.session_id(id),
    header~,
    inherited_event_count~,
    access~,
    read=fn(offset, length) {
      let events = stored_events(io, id)
      let start = offset.unwrap_or(0)
      let end = match length {
        Some(length) => (start + length).min(events.length())
        None => events.length()
      }
      let sliced : Array[@session.SessionEvent] = []
      for index in start..<end {
        sliced.push(events[index])
      }
      @agent_loop.SessionHandleReadResult::new(
        event_state=@session.Detached,
        events=sliced,
      )
    },
    append=fn(_events) {
      // Intentionally a no-op: the store's `on_event` tap (see `state.mbt`)
      // owns every event-row write, keyed by seq, so the loop's publication
      // batches and the tap can never double-write the same row.
    },
    flush=fn() { () },
    close=fn() { () },
  )
}

///|
/// All stored events of one session file, decoded. Line 1 is the header and
/// is skipped. An empty read means the file vanished between listing and
/// opening — surfaced as "not found".
fn stored_events(
  io : HostIo,
  id : String,
) -> Array[@session.SessionEvent] raise {
  let content = (io.read_session_file)(id)
  if content == "" {
    fail("session \"\{id}\" not found")
  }
  let events : Array[@session.SessionEvent] = []
  let mut first = true
  for line in content.split("\n").collect() {
    let trimmed = line.trim().to_string()
    if trimmed != "" {
      if first {
        first = false
        continue
      }
      match @session.event_from_json(@json.parse(trimmed)) {
        Ok(event) => events.push(event)
        Err(message) => fail("stored event decode failed: \{message}")
      }
    }
  }
  events
}

///|
/// The JSONL backend mounted under `sessionPersistence`. `open` refuses
/// missing sessions with the same message the seam's
/// `SessionPersistenceNotFoundError` renders.
fn host_persistence(io : HostIo) -> @agent_loop.SessionPersistence raise {
  @agent_loop.SessionPersistence::new(
    create=fn(header, inherited_event_count, _parent_source) {
      let id = header.id.value
      let inherited = inherited_event_count.value
      (io.write_session_file)(
        id,
        header_line_to_json(header, inherited).stringify() + "\n",
      )
      session_handle(io, id, header, inherited_event_count, @agent_loop.Write)
    },
    open=fn(id, access) {
      let content = (io.read_session_file)(id.value)
      if content == "" {
        fail("session \"\{id.value}\" not found")
      }
      let first = match content.split("\n").collect()[0] {
        line => line.trim().to_string()
      }
      let stored = stored_header_from_line(first)
      match @session.session_log_offset(stored.inherited_event_count) {
        Ok(offset) =>
          session_handle(io, id.value, stored.header, offset, access)
        Err(message) => fail(message)
      }
    },
  )
}
