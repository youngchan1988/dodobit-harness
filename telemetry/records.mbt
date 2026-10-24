// Capture-side record vocabulary for session telemetry: the one logical
// record per canonical session event, the backend sink contract, and the
// sharing vocabulary.
//
// Ported from deepseek-harness `packages/session/session-telemetry/src/index.ts`
// (174 lines): `SessionTelemetrySeverity` at `:56`, `SessionTelemetryRecord`
// at `:65-91`, `SessionTelemetrySink` at `:98-135`, and
// `SessionTelemetrySharingStatus` at `:140`.
//
// # Deviations from the TS source, all deliberate
//
// **`sourceEvent.envelope` is a typed struct, not the event minus `data`.**
// The TS `Omit<SessionEvent, 'data'>` spread becomes `TelemetryEnvelope`,
// which copies the five envelope fields the record carries; `body` is the
// event data as `Json` — the port's `SessionEventData` is a closed enum, so
// the exported copy is `event_to_json(event).data`'s detached snapshot, the
// same deep copy `structuredClone(data)` produced
// (chain theme 4: `snapshot_json_value`).
//
// **`attributes` is `Map[String, Json]` restricted to string/number values.**
// TS types it `Record<string, string | number>`; the port keeps one Json map
// and the constructors only insert the two admitted shapes.
//
// **`body: unknown` is `body : Json`.** Every producer path the coordinator
// feeds it carries JSON-serializable data by `Session.append`'s own
// validation; `unknown` has no port.

///|
/// The `session-telemetry/record` redaction waterfall's event name.
/// Source: `index.ts:44` the `Events` declaration.
pub let record_event : String = "session-telemetry/record"

///|
/// Severity of a telemetry record, pre-mapped at capture.
/// Source: `index.ts:56` `SessionTelemetrySeverity`.
pub(all) enum SessionTelemetrySeverity {
  Info
  Warn
  Error
} derive(Eq, @debug.Debug)

///|
/// The severity's own name, as backends and assertions spell it.
pub fn SessionTelemetrySeverity::name(
  self : SessionTelemetrySeverity,
) -> String {
  match self {
    Info => "info"
    Warn => "warn"
    Error => "error"
  }
}

///|
/// Ledger (session-log mirror) or ops (operational signal) channel.
/// Source: `index.ts:68`.
pub(all) enum SessionTelemetryChannel {
  Ledger
  Ops
} derive(Eq, @debug.Debug)

///|
/// The channel's own name.
pub fn SessionTelemetryChannel::name(self : SessionTelemetryChannel) -> String {
  match self {
    Ledger => "ledger"
    Ops => "ops"
  }
}

///|
/// The canonical event envelope a ledger record mirrors, without its data.
/// Source: `index.ts:67` `Omit<SessionEvent, 'data'>`.
pub(all) struct TelemetryEnvelope {
  /// Event sequence inside the session log.
  seq : @session.SessionSeq
  /// Unix epoch milliseconds at append.
  time : Int64
  /// The persisted unknown-type marker for logs written by a newer harness.
  ignorable : Bool
  /// The surface transition the event performed, if any.
  surface_op : @session.SurfaceOp?
  /// Replacement provenance, when the event replaced earlier events.
  source_event_seqs : Array[@session.SessionSeq]?
} derive(Eq, @debug.Debug)

///|
/// One logical record handed to a backend — the capture contract's whole
/// outbound vocabulary.
/// Source: `index.ts:65` `SessionTelemetryRecord`.
pub(all) struct SessionTelemetryRecord {
  /// Canonical envelope without data; `None` for operational records.
  source_event : (@session.SessionId, TelemetryEnvelope)?
  /// Ledger (session-log mirror) or ops (operational signal) channel.
  channel : SessionTelemetryChannel
  /// Unix epoch milliseconds — the source event's append time for ledger
  /// records, the emission time for ops records.
  time : Int64
  /// Pre-mapped alerting severity.
  severity : SessionTelemetrySeverity
  /// Identity attributes; see the coordinator's `identity_of`.
  attributes : Map[String, Json]
  /// The complete payload: a detached copy of the event's data for ledger
  /// records, or the op payload for ops records.
  body : Json
}

///|
/// The minimum backend contract the coordinator requires.
/// Source: `index.ts:98` `SessionTelemetrySink`.
pub(all) struct SessionTelemetrySink {
  /// Hand one record to the backend's pipeline — a non-blocking enqueue.
  /// A raising emit is contained by the coordinator and never reaches the
  /// session store's dispatch, the port's form of the TS containment.
  emit : (SessionTelemetryRecord) -> Unit raise Error
  /// Optional hint that a turn ended. `None` leaves the hint unimplemented,
  /// the stance the OTel backend takes.
  flush : (() -> Unit raise Error)?
  /// Flush whatever is queued and reach quiescence. Called at coordinator
  /// disposal after the shutdown markers; a failure warns.
  shutdown : () -> Unit raise Error
}

///|
/// Build one sink over its members.
pub fn telemetry_sink(
  emit~ : (SessionTelemetryRecord) -> Unit raise Error,
  shutdown~ : () -> Unit raise Error,
  flush? : () -> Unit raise Error,
) -> SessionTelemetrySink {
  { emit, flush, shutdown, }
}

///|
/// Deployment-selected session-sharing mode, not confirmation of delivery.
/// Source: `index.ts:140` `SessionTelemetrySharingStatus`.
pub(all) enum SessionTelemetrySharingStatus {
  Full
  FeedbackOnly
  Disabled
} derive(Eq, @debug.Debug)

///|
/// The sharing status's own name.
pub fn SessionTelemetrySharingStatus::name(
  self : SessionTelemetrySharingStatus,
) -> String {
  match self {
    Full => "full"
    FeedbackOnly => "feedback-only"
    Disabled => "disabled"
  }
}

///|
/// One string attribute, the identity map's most common entry.
pub fn attr_string(value : String) -> Json {
  Json::string(value)
}

///|
/// One integer attribute.
pub fn attr_int(value : Int) -> Json {
  Json::number(value.to_double())
}
