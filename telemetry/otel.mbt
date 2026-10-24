// The feedback-bounded OpenTelemetry backend policy.
//
// Ported from deepseek-harness
// `packages/session/session-telemetry-otel/src/index.ts` (278 lines): the
// mode vocabulary at `:31-37`, `isFeedback` at `:43-51`, `sharingStatusFor`
// at `:71-78`, the config validation at `:152-188`, the DISABLED feedback
// warning at `:39/:156-162`, the canonical-event check at `:226-232`, the
// severity mapping at `:132-136`, and the `emit`/`shutdown` shape at
// `:250-275`.
//
// # Deviations from the TS source, all deliberate
//
// **The OTel SDK pipeline is a host seam.** The TS backend builds a real
// `@opentelemetry/sdk-logs` reporter over an OTLP/HTTP exporter
// (`dsh-otel`'s `createSessionLogReporter`, byte-bounded queue, watchdog
// timers, shutdown deadline racing — `packages/telemetry/otel/src/*`).
// None of that infrastructure is portable; the port's backend hands each
// authorized record to a `SessionLogReporter` seam the host supplies, which
// owns batching, delivery, and shutdown draining. The reporter's record
// shape (`SessionLogRecord`) is typed here so the seam stays closed. The
// resource attributes the TS reporter stamped (`service.name`,
// `service.version`, `user.id`) travel in the seam's options.
//
// **`feedback/committed` capture is not ported.** The TS handler restored a
// detached session from the feedback package's committed snapshot
// (`index.ts:233-243`); `dsh-feedback` is not part of this port's package
// set, so only the canonical in-log feedback events authorize capture.
//
// **`shutdown` cannot race a deadline.** The provider shutdown and the
// outer timeout race in TS (`:259-275`); the port's synchronous shutdown
// hands control to the seam, which owns any deadline behavior (theme 1).
//
// **The `emit` drop is faithful.** Only a new canonical feedback submission
// authorizes capture; direct `emit` records are dropped for every provider
// (`:250-252`).

///|
/// Session-sharing policy selected by the backend's mode.
/// Source: `index.ts:31-34` `SessionTelemetryMode`.
pub(all) enum SessionTelemetryMode {
  FeedbackOnly
  Disabled
} derive(Eq, @debug.Debug)

///|
/// Default session-sharing policy.
/// Source: `index.ts:37` `DEFAULT_TELEMETRY_MODE`.
pub let default_telemetry_mode : SessionTelemetryMode = FeedbackOnly

///|
/// The warning DISABLED mode records for feedback that stays local.
/// Source: `index.ts:39`.
pub let disabled_feedback_warning : String = "OpenTelemetry session upload is DISABLED; this feedback is not uploaded through OpenTelemetry"

///|
/// The warning for events absent from the canonical session log.
/// Source: `index.ts:40`.
pub let non_canonical_event_warning : String = "session telemetry ignored an event absent from the canonical session log"

///|
/// OTel severity numbers for the Service Definition's three-level
/// vocabulary.
/// Source: `index.ts:132-136` `SEVERITY` over `SeverityNumber`.
pub fn otlp_severity_number(severity : SessionTelemetrySeverity) -> Int {
  match severity {
    Info => 9
    Warn => 13
    Error => 17
  }
}

///|
/// Whether one event is this Session's explicit feedback; fork seeds do not
/// authorize replay.
/// Source: `index.ts:43-51` `isFeedback`.
pub fn is_feedback(
  session : @session.Session,
  event : @session.SessionEvent,
) -> Bool {
  if event.seq.value < session.inherited_event_count.value {
    return false
  }
  match event.data {
    Extension("feedback/record", _) => true
    Extension("feedback/message-put", data) =>
      feedback_names_session(data, session.id().value)
    Extension("feedback/message-delete", data) =>
      feedback_names_session(data, session.id().value)
    _ => false
  }
}

///|
/// Whether one feedback event's `sessionId` field names the observing
/// session.
fn feedback_names_session(data : Json, session_id : String) -> Bool {
  match data {
    Object(entries) =>
      match entries.get("sessionId") {
        Some(String(id)) => id == session_id
        _ => false
      }
    _ => false
  }
}

///|
/// One canonical event with its separately owned Session identity and
/// redacted payload — the shape the reporter seam receives.
/// Source: `telemetry/otel/src/session-log.ts:20` `SessionLogRecord`.
pub(all) struct SessionLogRecord {
  /// The session the event belongs to.
  session_id : @session.SessionId
  /// Complete event envelope; data is the capture policy's exported copy.
  event : TelemetryEnvelope
  /// The redacted payload the record carried.
  data : Json
  /// Additional capture metadata.
  attributes : Map[String, Json]
  /// The OTel severity number; omitted values use INFO.
  severity_number : Int
}

///|
/// The host's OTLP delivery pipeline, as this backend consumes it: the port's
// stand-in for `ctx.otel.createSessionLogReporter`.
pub(all) struct SessionLogReporter {
  /// Report one session log record.
  report : (SessionLogRecord) -> Unit raise Error
  /// Flush queued requests and reach quiescence.
  shutdown : () -> Unit raise Error
}

///|
/// Build one reporter seam over its members.
pub fn session_log_reporter(
  report~ : (SessionLogRecord) -> Unit raise Error,
  shutdown~ : () -> Unit raise Error,
) -> SessionLogReporter {
  { report, shutdown, }
}

///|
/// The feedback-bounded backend: FEEDBACK_ONLY wires the reporter seam and an
/// on-demand coordinator that captures only when a canonical feedback event
/// authorizes the prefix; DISABLED constructs no pipeline and warns when
/// recorded feedback stays local.
/// Source: `index.ts:144` `OpenTelemetrySessionBackend`.
pub struct OtelSessionBackend[V] {
  /// Deployment-selected sharing mode.
  sharing : SessionTelemetrySharingStatus
  /// The capture coordinator (FEEDBACK_ONLY only).
  coordinator : SessionTelemetryCoordinator[V]?
  /// The delivery seam (FEEDBACK_ONLY only).
  reporter : SessionLogReporter?
  priv warning_sink : Ref[(String) -> Unit]
}

///|
/// Route DISABLED-mode feedback warnings and contained failures.
pub fn[V] OtelSessionBackend::set_warning_sink(
  self : OtelSessionBackend[V],
  sink : (String) -> Unit,
) -> Unit {
  self.warning_sink.val = sink
}

///|
/// The backend's sharing status.
pub fn[V] OtelSessionBackend::sharing(
  self : OtelSessionBackend[V],
) -> SessionTelemetrySharingStatus {
  self.sharing
}

///|
/// Install the backend on one session store. FEEDBACK_ONLY captures the
/// canonical-log prefix through a canonical feedback event; DISABLED only
/// warns.
/// Source: `index.ts:152-244` the constructor.
pub fn[V] OtelSessionBackend::new(
  ctx : @cordis.Context[V],
  sessions : @session.SessionStore,
  agents~ : @agent.AgentRegistry[V],
  mode? : SessionTelemetryMode = default_telemetry_mode,
  reporter~ : SessionLogReporter,
) -> OtelSessionBackend[V] {
  match mode {
    Disabled => {
      let self : OtelSessionBackend[V] = {
        sharing: Disabled,
        coordinator: None,
        reporter: None,
        warning_sink: { val: fn(_message) { () }, },
      }
      sessions.on_event(fn(session, event) {
        if is_feedback(session, event) {
          (self.warning_sink.val)(disabled_feedback_warning)
        }
      })
      self
    }
    FeedbackOnly => {
      // One shared warning sink: the private emit closure and the backend
      // struct warn through the same channel.
      let warning_sink : Ref[(String) -> Unit] = { val: fn(_message) { () }, }
      // The private sink: only records the coordinator produces reach the
      // reporter, and only with their source event intact.
      let sink : SessionTelemetrySink = {
        emit: fn(record) raise Error {
          match record.source_event {
            None => {
              (warning_sink.val)(
                "Session log record withheld: redaction removed sourceEvent",
              )
              ()
            }
            Some((session_id, envelope)) =>
              (reporter.report)({
                session_id,
                event: envelope,
                data: record.body,
                attributes: record.attributes,
                severity_number: otlp_severity_number(record.severity),
              })
          }
        },
        flush: None,
        shutdown: fn() raise Error { (reporter.shutdown)() },
      }
      let coordinator = SessionTelemetryCoordinator::new(
        ctx,
        sessions,
        agents~,
        backend=sink,
        options=capture_options(capture=OnDemand, include_history=true),
      )
      let self : OtelSessionBackend[V] = {
        sharing: FeedbackOnly,
        coordinator: Some(coordinator),
        reporter: Some(reporter),
        warning_sink,
      }
      sessions.on_event(fn(session, event) {
        if !is_feedback(session, event) {
          return
        }
        // Only the canonical appended event authorizes this exact prefix.
        match session.event_at(event.seq) {
          Some(canonical) =>
            if canonical.seq != event.seq {
              (self.warning_sink.val)(non_canonical_event_warning)
              return
            }
          None => {
            (self.warning_sink.val)(non_canonical_event_warning)
            return
          }
        }
        coordinator.capture_session(session, through_seq=event.seq)
      })
      self
    }
  }
}

///|
/// Drop direct records. Only a new canonical feedback submission can
/// authorize capture, for every provider.
/// Source: `index.ts:250-252` `emit`.
pub fn[V] OtelSessionBackend::emit(
  self : OtelSessionBackend[V],
  _record : SessionTelemetryRecord,
) -> Unit {
  let _ = self
  ()
}

///|
/// Drain queued delivery through the reporter seam.
/// Source: `index.ts:259-275` `shutdown`.
pub fn[V] OtelSessionBackend::shutdown(self : OtelSessionBackend[V]) -> Unit {
  match self.reporter {
    None => ()
    Some(reporter) =>
      match (Ok((reporter.shutdown)()) catch { error => Err(error) }) {
        Ok(_) => ()
        Err(error) =>
          (self.warning_sink.val)(
            "telemetry: backend shutdown failed: " + error.to_string(),
          )
      }
  }
}
