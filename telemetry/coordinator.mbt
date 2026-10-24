// The telemetry capture coordinator.
//
// Ported from deepseek-harness
// `packages/session/session-telemetry/src/coordinator.ts` (305 lines): the
// `SessionTelemetryCoordinator` at `:75-253`, `captureSession` at `:151-164`,
// `adopt` at `:173-177`, `captureEvent` at `:180-195`, `redact` at `:205-207`,
// `deliver` at `:210-213`, `hintFlush` at `:216-218`, `relayAgentError` at
// `:221-239`, `contain` at `:246-252`, `shutdownRecord` at `:259-267`,
// `severityOf` at `:270-282`, `errorDetail` at `:285-288`, and `identityOf`
// at `:291-305`.
//
// # Deviations from the TS source, all deliberate
//
// **Synchronous listeners over the session store, contained.** TS registers
// `ctx.on('session/created' | 'session/disposed' | 'session/event' |
// 'session/flush')`; the port subscribes through `SessionStore::on_*`, whose
// listeners may raise to veto — the coordinator's subscriptions catch every
// failure and route it to the warning sink, because nothing from the backend
// may escape into the store's dispatch (the same containment `contain`
// provided at `:246`). The `agent/error` relay subscribes through the agent
// registry's notification bus, whose payload is the port's
// `AgentNotification::Error(turn, step, message)` — the arbitrary thrown
// value `errorDetail` normalized is already a string there.
//
// **The handoff cursor is an id-keyed map on the coordinator, not a
// module-scoped WeakMap.** TS keeps `handoffCursor` as module ambient state
// keyed by the `Session` object so a re-adopting fiber resumes after its own
// cursor (`coordinator.ts:58-64`). The port has no object identity to key on
// (chain theme 5) and no HMR fiber handover, so each coordinator owns
// `Map[session-id, Int]`; a fresh coordinator re-hands history, which the
// TS documentation already names the safe fallback ("a missing entry safely
// means re-hand everything").
//
// **The redaction waterfall is a dedicated listener table.** The delivered
// cordis kernel carries `EventValue` as a closed four-arm enum, which cannot
// carry a `SessionTelemetryRecord`; the port hosts the waterfall it owns the
// same way `system-prompt/waterfall.mbt` hosts `system-prompt/assemble`.
//
// **`session.firstLifecycleSeq` is the port's `first_live_seq`.** The offset
// where this lifecycle's own events begin; inherited fork history before it
// is skipped unless `include_history` is set.
//
// **`shutdown()` cannot await.** The disposal effect calls the backend's
// `shutdown` synchronously (theme 1); a backend with asynchronous draining
// owns that work behind its own seam.

///|
/// Whether capture follows live events or reads the canonical log only when
/// requested.
/// Source: `coordinator.ts:30` `SessionTelemetryCapture`.
pub(all) enum SessionTelemetryCapture {
  Live
  OnDemand
} derive(Eq, @debug.Debug)

///|
/// Backend-selected capture mode and history policy.
/// Source: `coordinator.ts:33-38` `SessionTelemetryCaptureOptions`.
pub(all) struct SessionTelemetryCaptureOptions {
  /// Follow live events, or wait for explicit capture; the TS default is
  /// live, spelled here as `None`.
  capture : SessionTelemetryCapture?
  /// Include inherited fork history and stored history from earlier
  /// lifecycles; defaults to false.
  include_history : Bool
}

///|
/// The options with the TS defaults applied.
pub fn capture_options(
  capture? : SessionTelemetryCapture,
  include_history? : Bool = false,
) -> SessionTelemetryCaptureOptions {
  { capture, include_history, }
}

///|
/// One registered redaction listener.
priv struct RecordHook {
  id : Int
  callback : (SessionTelemetryRecord, () -> SessionTelemetryRecord raise Error) -> SessionTelemetryRecord raise Error
}

///|
/// Install the telemetry capture side onto one session store for one
/// backend.
/// Source: `coordinator.ts:75` `SessionTelemetryCoordinator`.
pub struct SessionTelemetryCoordinator[V] {
  priv backend : SessionTelemetrySink
  priv options : SessionTelemetryCaptureOptions
  /// Sessions adopted by THIS coordinator and still live, keyed by session
  /// id for double-adoption protection and the teardown sweep.
  priv adopted : @util.KeyedValues[String, @session.SessionId]
  /// The handoff cursor: per session, the highest log offset handed to the
  /// backend. See the header's cursor deviation note.
  priv cursors : Map[String, Int]
  /// The `session-telemetry/record` waterfall's listener table.
  priv hooks : Array[RecordHook]
  priv next_hook_id : Ref[Int]
  /// Where contained capture failures land; the default drops them.
  priv warning_sink : Ref[(String) -> Unit]
  /// Where adopted session ids retire on disposal.
  priv detach_store : Ref[(@session.SessionId) -> Unit]
}

///|
/// Create one coordinator and install its capture subscriptions. Live
/// capture adopts every session the store already holds, then follows
/// created, appended, flushed, and disposed sessions plus the agent-error
/// relay; on-demand capture installs none of them.
pub fn[V] SessionTelemetryCoordinator::new(
  ctx : @cordis.Context[V],
  sessions : @session.SessionStore,
  agents~ : @agent.AgentRegistry[V],
  backend~ : SessionTelemetrySink,
  options? : SessionTelemetryCaptureOptions = capture_options(),
) -> SessionTelemetryCoordinator[V] {
  let self : SessionTelemetryCoordinator[V] = {
    backend,
    options,
    adopted: @util.KeyedValues::new(),
    cursors: Map([]),
    hooks: [],
    next_hook_id: { val: 0, },
    warning_sink: { val: fn(_message) { () }, },
    detach_store: { val: fn(_id) { () }, },
  }
  if options.capture.unwrap_or(Live) is Live {
    sessions.on_created(fn(session) {
      self.contain(fn() { self.adopt(session) })
    })
    // Capture the shutdown marker at the session's own termination edge,
    // then retire the adopted entry.
    sessions.on_disposed(fn(session) {
      self.contain(fn() {
        if !self.retire(session) {
          return
        }
        self.deliver(Some(session), shutdown_record(session), None)
      })
    })
    sessions.on_event(fn(session, event) {
      self.contain(fn() { self.capture_event(session, event) })
    })
    sessions.on_flush(fn(session) {
      self.contain(fn() {
        if self.adopted.has(session.id().value) {
          match self.backend.flush {
            Some(flush) => flush()
            None => ()
          }
        }
        ()
      })
    })
    let _detach_notifications = agents.on_notification(
      fn(agent, notification) {
        match notification {
          Error(turn, step, message) =>
            self.contain(fn() {
              self.relay_agent_error(agent, turn, step, message)
            })
          _ => ()
        }
        Ok(())
      },
      ctx,
    )
    for session in sessions.list() {
      self.adopt(session)
    }
  }
  self
}

///|
/// Route contained capture failures to one sink. A failing capture step must
/// never reach the session store's dispatch.
/// Source: `:246-252` `contain` + `ctx.logger.warn`.
pub fn[V] SessionTelemetryCoordinator::set_warning_sink(
  self : SessionTelemetryCoordinator[V],
  sink : (String) -> Unit,
) -> Unit {
  self.warning_sink.val = sink
}

///|
/// Register one redaction listener. The innermost `next` passes the record
/// through unchanged — this package ships no rules.
/// Source: `index.ts:44` the `session-telemetry/record` declaration.
pub fn[V] SessionTelemetryCoordinator::on_record(
  self : SessionTelemetryCoordinator[V],
  listener : (SessionTelemetryRecord, () -> SessionTelemetryRecord raise Error) -> SessionTelemetryRecord raise Error,
) -> () -> Bool {
  let id = self.next_hook_id.val
  self.next_hook_id.val = id + 1
  self.hooks.push({ id, callback: listener, })
  fn() -> Bool {
    let mut found = -1
    for index, hook in self.hooks {
      if found < 0 && hook.id == id {
        found = index
      }
    }
    if found < 0 {
      false
    } else {
      let _ = self.hooks.remove(found)
      true
    }
  }
}

///|
/// Run one capture-side step with its exception contained.
/// Source: `:246-252` `contain`.
fn[V] SessionTelemetryCoordinator::contain(
  self : SessionTelemetryCoordinator[V],
  step : () -> Unit raise Error,
) -> Unit {
  let outcome : Result[Unit, Error] = Ok(step()) catch { error => Err(error) }
  match outcome {
    Ok(_) => ()
    Err(error) =>
      (self.warning_sink.val)(
        "telemetry: capture step failed: " + error.to_string(),
      )
  }
}

///|
/// Copy, redact, and hand over the canonical session-log suffix after the
/// handoff cursor, optionally stopping at an inclusive sequence boundary.
/// Containment is per event: one rejected record is withheld fail-closed
/// while the rest of the replay proceeds.
/// Source: `:151-164` `captureSession`.
pub fn[V] SessionTelemetryCoordinator::capture_session(
  self : SessionTelemetryCoordinator[V],
  session : @session.Session,
  through_seq? : @session.SessionSeq,
) -> Unit {
  let start = session.first_live_seq.value
  let cursor = match self.cursor_of(session) {
    Some(cursor) => cursor
    None =>
      if self.options.include_history || start == 0 {
        -1
      } else {
        start - 1
      }
  }
  let from = if cursor < 0 {
    None
  } else {
    match @session.session_log_offset(cursor + 1) {
      Ok(offset) => Some(offset)
      Err(_) => None
    }
  }
  let events = session.snapshot_events(from?)
  for event in events {
    match through_seq {
      Some(bound) => if event.seq.value > bound.value { break }
      None => ()
    }
    self.contain(fn() { self.capture_event(session, event) })
  }
}

///|
/// The session's handoff cursor, or `None` when nothing was handed yet.
fn[V] SessionTelemetryCoordinator::cursor_of(
  self : SessionTelemetryCoordinator[V],
  session : @session.Session,
) -> Int? {
  self.cursors.get(session.id().value)
}

///|
/// Adopt a session and replay after its handoff cursor, then follow live
/// events. A second adoption is a no-op.
/// Source: `:173-177` `adopt`.
fn[V] SessionTelemetryCoordinator::adopt(
  self : SessionTelemetryCoordinator[V],
  session : @session.Session,
) -> Unit {
  if self.adopted.has(session.id().value) {
    return
  }
  self.adopted.set(session.id().value, session.id())
  self.capture_session(session)
}

///|
/// Retire one adopted session; `false` when it was not adopted here.
fn[V] SessionTelemetryCoordinator::retire(
  self : SessionTelemetryCoordinator[V],
  session : @session.Session,
) -> Bool {
  self.adopted.delete(session.id().value)
}

///|
/// Copy, redact, and hand one canonical event to the backend.
/// Source: `:180-195` `captureEvent`.
fn[V] SessionTelemetryCoordinator::capture_event(
  self : SessionTelemetryCoordinator[V],
  session : @session.Session,
  event : @session.SessionEvent,
) -> Unit raise Error {
  let envelope : TelemetryEnvelope = {
    seq: event.seq,
    time: event.time,
    ignorable: event.ignorable,
    surface_op: event.surface_op,
    source_event_seqs: event.source_event_seqs,
  }
  let body = match @util.snapshot_json_value(event_data_json(event)) {
    Some(copy) => copy
    None => Json::null()
  }
  self.deliver(
    Some(session),
    {
      source_event: Some((session.id(), envelope)),
      channel: Ledger,
      time: event.time,
      severity: severity_of(event),
      attributes: identity_of(session, event),
      body,
    },
    Some(event.seq.value),
  )
}

///|
/// The event's data as the exported JSON copy — the same value
/// `event_to_json` persists under `"data"`.
fn event_data_json(event : @session.SessionEvent) -> Json {
  match @session.event_to_json(event) {
    Object(entries) =>
      match entries.get("data") {
        Some(data) => data
        None => Json::null()
      }
    _ => Json::null()
  }
}

///|
/// Run the redaction waterfall at capture time. The innermost `next` passes
/// the record through unchanged.
/// Source: `:205-207` `redact`.
fn[V] SessionTelemetryCoordinator::redact(
  self : SessionTelemetryCoordinator[V],
  record : SessionTelemetryRecord,
) -> SessionTelemetryRecord raise Error {
  let hooks = self.hooks.copy()
  fn run(
    index : Int,
    current : SessionTelemetryRecord,
  ) -> SessionTelemetryRecord raise Error {
    if index >= hooks.length() {
      return current
    }
    let hook = hooks[index]
    (hook.callback)(current, fn() { run(index + 1, current) })
  }
  run(0, record)
}

///|
/// Hand one redacted record to the backend, then advance the ledger cursor.
/// Source: `:210-213` `deliver`.
fn[V] SessionTelemetryCoordinator::deliver(
  self : SessionTelemetryCoordinator[V],
  session : @session.Session?,
  record : SessionTelemetryRecord,
  seq : Int?,
) -> Unit raise Error {
  (self.backend.emit)(self.redact(record))
  match (session, seq) {
    (Some(session), Some(seq)) => self.cursors[session.id().value] = seq
    _ => ()
  }
}

///|
/// Relay one `agent/error` notification as an `agent-error` operational
/// record.
/// Source: `:221-239` `relayAgentError`.
fn[V] SessionTelemetryCoordinator::relay_agent_error(
  self : SessionTelemetryCoordinator[V],
  agent : @agent.Agent[V],
  turn : Int,
  step : Int,
  message : String,
) -> Unit raise Error {
  let attributes : Map[String, Json] = Map([])
  attributes["telemetry.op"] = attr_string("agent-error")
  attributes["session.id"] = attr_string(agent.session.id().value)
  attributes["agent.id"] = attr_string(agent.id().value)
  attributes["error.name"] = attr_string("Error")
  attributes["turn"] = attr_int(turn)
  attributes["step"] = attr_int(step)
  self.deliver(
    Some(agent.session),
    {
      source_event: None,
      channel: Ops,
      time: now_millis(),
      severity: Error,
      attributes,
      body: Json::object({
        "name": Json::string("Error"),
        "message": Json::string(message),
      }),
    },
    None,
  )
}

///|
/// One process-stable clock reading; tests override through `set_clock`.
let telemetry_clock : Ref[() -> Int64] = { val: fn() { 0L }, }

///|
/// The current epoch-millisecond reading.
fn now_millis() -> Int64 {
  (telemetry_clock.val)()
}

///|
/// Override the capture clock (tests).
pub fn set_telemetry_clock(clock : () -> Int64) -> Unit {
  telemetry_clock.val = clock
}

///|
/// Build the per-session clean-exit marker.
/// Source: `:259-267` `shutdownRecord`.
fn shutdown_record(session : @session.Session) -> SessionTelemetryRecord {
  let attributes : Map[String, Json] = Map([])
  attributes["telemetry.op"] = attr_string("shutdown")
  attributes["session.id"] = attr_string(session.id().value)
  {
    source_event: None,
    channel: Ops,
    time: now_millis(),
    severity: Info,
    attributes,
    body: Json::object({ "op": Json::string("shutdown") }),
  }
}

///|
/// Map an event's own outcome flag to the pre-baked alerting severity.
/// Source: `:270-282` `severityOf`.
fn severity_of(event : @session.SessionEvent) -> SessionTelemetrySeverity {
  match event.data {
    ToolResult(data) => if data.error != None { Error } else { Info }
    TurnEnd(data) =>
      match data.reason {
        Error(_) => Error
        _ => Info
      }
    _ => Info
  }
}

///|
/// Build the minimal identity attributes: envelope plus self-contained
/// header facts.
/// Source: `:291-305` `identityOf`.
fn identity_of(
  session : @session.Session,
  event : @session.SessionEvent,
) -> Map[String, Json] {
  let attributes : Map[String, Json] = Map([])
  attributes["session.id"] = attr_string(session.id().value)
  attributes["session.format_version"] = attr_int(session.header.version)
  attributes["event.type"] = attr_string(event.event_type())
  attributes["event.seq"] = attr_int(event.seq.value)
  match session.header.cwd {
    Some(cwd) => attributes["session.cwd"] = attr_string(cwd)
    None => ()
  }
  match session.header.parent_session {
    Some(parent) => attributes["session.parent_id"] = attr_string(parent.value)
    None => ()
  }
  // The durable fork boundary and lineage: the child ledger is complete;
  // parent_id and seed_length identify which leading events were inherited.
  if session.header.is_seeded {
    attributes["session.seed_length"] = attr_int(
      session.inherited_event_count.value,
    )
  }
  attributes
}
