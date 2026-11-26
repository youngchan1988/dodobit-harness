// The background-job vocabulary shared by producers, the registry, and its
// consumers.
//
// Ported from deepseek-harness `packages/jobs/jobs/src/types.ts` (309 lines)
// and `src/view.ts` (99 lines): the statuses, channels, and kinds at
// `view.ts:19/:32/:45`, `JobChunk` at `:48`, `JobView` at `:64`, the
// producer and registry contracts at `types.ts:16-309`, and the durable
// `job/registered` / `job/settled` payloads at `types.ts:53-66`.
//
// # Deviations from the TS source, all deliberate
//
// **`JobHooks.done` is a settle callback, not a Promise.** The TS producer
// returns hooks whose `done` resolves when work finishes; the synchronous
// port has no scheduler to await, so the producer instead RECEIVES a
// `settle : (JobOutcome) -> Unit` it calls exactly once when its work ends.
// First-wins semantics are the registry's, unchanged: a second settle after
// a kill or teardown settlement is dropped.
//
// **The pull-source pump drains on read, not on a timer.** TS pumps each
// source every `pumpPollMs`; the port drains every source synchronously
// before each registry read and once more at settlement — the same
// "ring holds every byte before settlement trims it" contract with the
// cadence owned by the reads themselves (theme 1).
//
// **Job ids are counter-minted, not UUID-derived.** `<kind>-<counter hex>`
// replaces `randomUUID().slice(0, 16)`; the registry guarantees uniqueness
// the same way (retry on collision), and the port's ids stay predictable.
//
// **`JobError` is the closed `JobsError` plus a code accessor.** Upstream
// added a `JobError extends HarnessError` whose `code` is one of six
// machine-routable values; the port's `JobsError` already distinguishes the
// same failures, so `JobsError::code()` answers the upstream code (or
// `None` for the plain `Error` sites) and `job_error_codes` mirrors the
// closed table. `JOB_OWNER_REGISTRY_UNAVAILABLE` is declared for wire
// compatibility but has no producer: the agent registry is a required
// constructor argument here, so it cannot be missing at runtime. Tool
// results re-express a coded failure as the port's `HarnessError`, whose
// name is `HarnessError` rather than `JobError` because MoonBit has no
// subclassing (see `llm/error.mbt`).
//
// **A producer's exit code rides the settlement.** `JobOutcome.exitCode`
// and `JobView.exitCode` (added upstream in 0.2.3-alpha.2) are ported
// verbatim: the value is recorded at settlement and projected only while
// settled.
//
// **`{ owners: 'scope' }` subscriptions take the scope key directly.** The
// TS filter derives the chain from the subscribing context; the port's
// `subscribe` accepts the scope key the caller already holds.
//
// **The abstract `JobRegistry` seam is not split out.** `@dsh-jobs` exists
// to let a second implementation replace the local one through cordis
// service loading; the port has one implementation and one host wiring, so
// the contract (`jobs/src/index.ts:88-196`) and the local registry
// (`jobs-local`) land as one package with the semantics documented here.
// `installJobArchiveAdmission` (`jobs/src/archive-admission.ts`) merges the
// registry into a `dsh-workspace` family this port does not carry and is
// not ported.

///|
/// The `JobId` brand. Source: `jobs/src/brand.ts`.
pub(all) enum JobIdTag {
  JobIdTag
} derive(Eq, @debug.Debug)

///|
/// The `JobId` brand over the raw id string.
pub type JobId = @util.Branded[JobIdTag]

///|
/// Brand a job identifier.
pub fn job_id(id : String) -> JobId {
  @util.brand_string(id, JobIdTag)
}

///|
/// Job lifecycle: `running`, optionally `stopping`, then exactly one
/// terminal status.
/// Source: `view.ts:19` `JobStatus`.
pub(all) enum JobStatus {
  Running
  Stopping
  Completed
  Killed
  Failed
} derive(Eq, @debug.Debug)

///|
/// The status's own name.
pub fn JobStatus::name(self : JobStatus) -> String {
  match self {
    Running => "running"
    Stopping => "stopping"
    Completed => "completed"
    Killed => "killed"
    Failed => "failed"
  }
}

///|
/// Whether one status is terminal.
/// Source: `jobs-local/src/index.ts:121-123` `isTerminal`.
pub fn JobStatus::is_terminal(self : JobStatus) -> Bool {
  self is Completed || self is Killed || self is Failed
}

///|
/// Stream label of one output chunk: `stdout` and `stderr` reach the model's
/// consuming read; `log` marks producer narration only observers see.
/// Source: `view.ts:45` `JobChannel`.
pub(all) enum JobChannel {
  Stdout
  Stderr
  Log
} derive(Eq, @debug.Debug)

///|
/// The channel's own name.
pub fn JobChannel::name(self : JobChannel) -> String {
  match self {
    Stdout => "stdout"
    Stderr => "stderr"
    Log => "log"
  }
}

///|
/// Why a job settled: its producer finished, a kill ran first, or owner or
/// service teardown cancelled it.
/// Source: `types.ts:247` `JobSettleCause`.
pub(all) enum JobSettleCause {
  Producer
  Kill
  Teardown
} derive(Eq, @debug.Debug)

///|
/// The cause's own name.
pub fn JobSettleCause::name(self : JobSettleCause) -> String {
  match self {
    Producer => "producer"
    Kill => "kill"
    Teardown => "teardown"
  }
}

///|
/// One chunk of a job's output ring.
/// Source: `view.ts:48` `JobChunk`.
pub(all) struct JobChunk {
  /// Absolute offset of the chunk's first byte; offsets never move once
  /// assigned.
  at : Int
  /// Chunk text exactly as appended (possibly tail-trimmed by retention).
  text : String
  /// Stream label, when the producer supplied one.
  channel : JobChannel?
  /// Bytes immediately before this chunk were lost.
  gap_before : Bool
} derive(Eq, @debug.Debug)

///|
/// The ring's absolute coordinates and complete-stream files.
/// Source: `view.ts:98` `JobView.output`.
pub(all) struct JobOutputView {
  /// The offset the next chunk starts at (0 while nothing was written).
  total : Int
  /// The oldest retained byte; greater than zero exactly when retention
  /// dropped the head.
  earliest : Int
  /// The spill files the job's pull sources currently keep, deduplicated;
  /// `None` while no source keeps one.
  spill_paths : Array[String]?
} derive(Eq, @debug.Debug)

///|
/// Read-only projection of one job — a fresh value per call, never live
/// registry state.
/// Source: `view.ts:64` `JobView`.
pub(all) struct JobView {
  /// The registry-issued id.
  id : JobId
  /// The producer kind.
  kind : String
  /// The producer-supplied one-line label.
  label : String
  /// Owning session; `None` for an unowned job, which every caller can see.
  owner : @session.SessionId?
  /// Producer-owned cap for complete model-facing notices and reads, in
  /// UTF-8 bytes.
  output_limit_bytes : Int?
  /// Current lifecycle state.
  status : JobStatus
  /// The producer's live progress line; cleared at settlement.
  progress : String?
  /// Terminal reason; a recorded kill reason is merged in.
  detail : String?
  /// Exit code of the process the job ran, once settled, for a producer
  /// that reports one. A nonzero code on a `completed` job means the
  /// command reported failure while the job itself finished.
  exit_code : Int?
  /// Epoch ms when the job was registered.
  started_at : Int64
  /// Epoch ms when the job settled; `None` while live.
  finished_at : Int64?
  /// The output ring's coordinates and spill files.
  output : JobOutputView
} derive(Eq, @debug.Debug)

///|
/// Tool dispatch that created a job; nested calls retain their root
/// invocation.
/// Source: `types.ts:16` `JobToolCall`.
pub(all) struct JobToolCall {
  /// Exact invocation, including a PTC sub-call when applicable.
  call_id : @llm.ToolCallId
  /// Root model-requested invocation owning this execution.
  root_call_id : @llm.ToolCallId
} derive(Eq, @debug.Debug)

///|
/// Options for one handle append.
/// Source: `types.ts:119` `JobAppendOptions`.
pub(all) struct JobAppendOptions {
  /// Stream label for the chunk.
  channel : JobChannel?
  /// Marks that producer-side bytes before this chunk were lost.
  gap_before : Bool
} derive(Eq, @debug.Debug)

///|
/// Terminal result supplied by a producer through settle.
/// Source: `types.ts:68` `JobOutcome`.
pub(all) struct JobOutcome {
  /// How the job ended.
  status : JobStatus
  /// Terminal reason rendered into status lines.
  detail : String?
  /// Exit code of the process the job ran, for a producer that runs one.
  /// Source: `types.ts:75` `JobOutcome.exitCode` (added in 0.2.3-alpha.2).
  exit_code : Int?
  /// Return value for jobs whose result is a value rather than a stream;
  /// handed out once by the model's next read.
  result : String?
} derive(Eq, @debug.Debug)

///|
/// One incremental read from a job output source.
/// Source: `types.ts:86` `JobSourceRead`.
pub(all) struct JobSourceRead {
  /// Text captured since the requested offset.
  text : String
  /// Whole-stream offset to resume from on the next read.
  next_offset : Int
  /// Whether the requested offset slid out of the retained window.
  lossy : Bool
  /// Host path of a file holding the complete stream, when the source
  /// currently keeps one.
  spill_path : String?
} derive(Eq, @debug.Debug)

///|
/// A pull source the registry drains into the job's output ring.
/// Source: `types.ts:108` `JobOutputSource`, with the throwing `read`
/// surfaced as `Result` so the registry's per-source containment keeps its
/// shape.
pub(all) struct JobOutputSource {
  /// Stream label attached to every chunk this source yields.
  channel : JobChannel?
  /// Read everything captured since `from_byte` without consuming it.
  read : (Int) -> Result[JobSourceRead, String]
}

///|
/// Producer face of one registered job, handed to `JobSpec::run` and valid
/// for the job's whole life. Writes staged inside the starter call are
/// retained and become visible with the registration commit; after
/// settlement, writes log and drop.
/// Source: `types.ts:139` `JobHandle`.
pub(all) struct JobHandle {
  /// The registry-issued id.
  id : JobId
  /// Append one chunk to the output ring; an empty chunk is dropped.
  append : (String, JobAppendOptions?) -> Unit
  /// Replace the live progress line; settlement clears it.
  update_progress : (String) -> Unit
  /// Report the terminal outcome; the registry settles the record. Calling
  /// after a forced settlement is dropped, and a settle staged inside the
  /// starter applies with the registration commit.
  settle : (JobOutcome) -> Unit
}

///|
/// Producer declaration handed back by `JobSpec::run`: the runtime controls
/// work through `cancel`. The terminal outcome arrives through the handle's
/// `settle`.
/// Source: `types.ts:158` `JobHooks` with the done-Promise deviation above.
pub(all) struct JobHooks {
  /// Request termination. Must be idempotent; a raise propagates without
  /// changing job state.
  cancel : (String?) -> Unit raise Error
}

///|
/// Producer declaration passed to `LocalJobRegistry::start`.
/// Source: `types.ts:179` `JobSpec`.
pub(all) struct JobSpec {
  /// Producer kind — also the id prefix.
  kind : String
  /// One-line model-facing label.
  label : String
  /// Owning session; `None` creates an unowned job.
  owner : @session.SessionId?
  /// Creating tool invocation, retained in the durable lifecycle records.
  tool_call : JobToolCall?
  /// Optional UTF-8 byte cap for complete model-facing notices or reads.
  output_limit_bytes : Int?
  /// Pull sources the registry drains into the ring.
  output : Array[JobOutputSource]
  /// Start the work and return its control hooks synchronously.
  run : (JobHandle) -> JobHooks raise Error
}

///|
/// Output and post-read state returned by the consuming read.
/// Source: `types.ts:216` `JobRead`.
pub(all) struct JobRead {
  /// Ring chunks appended since the model cursor, in offset order.
  chunks : Array[JobChunk]
  /// Whether the cursor fell below the oldest retained byte.
  lossy : Bool
  /// The producer's result, handed out by the first read after settlement
  /// only.
  result : String?
  /// The job's state at read time.
  job : JobView
} derive(Eq, @debug.Debug)

///|
/// Result of one non-consuming read.
/// Source: `types.ts:228` `JobOutputRead`.
pub(all) struct JobOutputRead {
  /// Retained chunks overlapping `[from, total)`, in offset order.
  chunks : Array[JobChunk]
  /// Offset to resume from — always a chunk boundary.
  next : Int
  /// Whether `from` fell below the oldest retained byte.
  lossy : Bool
} derive(Eq, @debug.Debug)

///|
/// One lifecycle or output event.
/// Source: `types.ts:255` `JobEvent`.
pub(all) enum JobEvent {
  /// Registration commit or progress line change.
  Registered(JobView)
  Progress(JobView)
  /// The stopping transition.
  Stopping(JobView)
  /// Removal from the visible set.
  Removed(JobView)
  /// A settlement: the terminal projection, the cause, and whether it
  /// released a live wait.
  Settled(JobView, JobSettleCause, Bool)
  /// The ring advanced: the id, the optional owner, and the new total.
  Output(JobId, @session.SessionId?, Int)
}

///|
/// Who a subscription hears about: one owner's jobs plus every unowned job,
/// everything, or the owners composed under one scope.
/// Source: `types.ts:290` `JobEventFilter`.
pub(all) enum JobEventFilter {
  /// That session's jobs plus every unowned job.
  Owner(@session.SessionId)
  /// Every job.
  AllOwners
  /// The owners composed under the subscribing scope.
  OwnersScope(@scope.ScopeKey)
}

///|
/// One registered event listener.
pub type JobEventListener = (JobEvent) -> Unit raise Error

///|
/// The outcome of a kill request.
/// Source: `jobs/src/index.ts:163` `'requested' | 'already-finished'`.
pub(all) enum KillRequest {
  Requested
  AlreadyFinished
} derive(Eq, @debug.Debug)

///|
/// Every failure the registry raises. The port's closed form of the TS
/// `throw` sites in `jobs-local/src/index.ts`.
pub(all) suberror JobsError {
  /// No attached job controller serves the spec's owner.
  NoController
  /// The kind or label was empty.
  InvalidIdentity(String)
  /// `outputLimitBytes` was not a positive integer.
  InvalidOutputLimit(String)
  /// The owner session has no live agent, or ownership needs the registry.
  OwnerUnavailable(String)
  /// The per-owner active-job limit was reached.
  LimitReached(Int)
  /// Unknown job id.
  UnknownJob(String)
  /// The job belongs to another session.
  ForeignJob(String)
  /// The job is still live.
  StillLive(String)
  /// A read offset or wait timeout was invalid.
  InvalidArgument(String)
  /// The session log rejected a lifecycle record.
  Session(String)
}

///|
/// Every `JobsError` code the upstream `JobError` declares.
/// Source: `jobs/src/error.ts` `JOB_ERROR_CODES` (added in 0.2.3-alpha.2).
/// `JOB_OWNER_REGISTRY_UNAVAILABLE` has no producer in this port: the agent
/// registry is a required `LocalJobRegistry::new` argument, so a registry
/// that resolves owners cannot lack it (see `registry.mbt`).
pub let job_error_codes : Array[String] = [
  "JOB_CONTROLLER_UNAVAILABLE", "JOB_NOT_FOUND", "JOB_FOREIGN_SESSION", "JOB_OWNER_NOT_LIVE",
  "JOB_OWNER_REGISTRY_UNAVAILABLE", "JOB_LIMIT_REACHED",
]

///|
/// The stable code one failure routes on, or `None` when upstream raises a
/// plain `Error` for it (an invalid kind/label/limit or wait argument, a
/// still-live removal, or a session-log failure).
/// Source: `error.ts` `JobErrorCode`.
pub fn JobsError::code(self : JobsError) -> String? {
  match self {
    NoController => Some("JOB_CONTROLLER_UNAVAILABLE")
    UnknownJob(_) => Some("JOB_NOT_FOUND")
    ForeignJob(_) => Some("JOB_FOREIGN_SESSION")
    OwnerUnavailable(_) => Some("JOB_OWNER_NOT_LIVE")
    LimitReached(_) => Some("JOB_LIMIT_REACHED")
    InvalidIdentity(_)
    | InvalidOutputLimit(_)
    | StillLive(_)
    | InvalidArgument(_)
    | Session(_) => None
  }
}

///|
/// Re-express one raised value as `(message, code)` when it is a coded
/// `JobsError`. Consumers that must surface the code through another error
/// vocabulary (the tool result's `HarnessError`) use this instead of matching
/// every arm.
pub fn jobs_error_info(error : Error) -> (String, String)? {
  match error {
    NoController as raised =>
      Some((raised.message(), "JOB_CONTROLLER_UNAVAILABLE"))
    UnknownJob(_) as raised => Some((raised.message(), "JOB_NOT_FOUND"))
    ForeignJob(_) as raised => Some((raised.message(), "JOB_FOREIGN_SESSION"))
    OwnerUnavailable(_) as raised =>
      Some((raised.message(), "JOB_OWNER_NOT_LIVE"))
    LimitReached(_) as raised => Some((raised.message(), "JOB_LIMIT_REACHED"))
    _ => None
  }
}

///|
/// The message of one jobs failure.
pub fn JobsError::message(self : JobsError) -> String {
  match self {
    NoController =>
      "background jobs unavailable: no job controller serves this agent (load the job tools in its composition)"
    InvalidIdentity(subject) =>
      "invalid job " + subject + ": expected a non-empty string"
    InvalidOutputLimit(value) =>
      "invalid outputLimitBytes: expected a positive safe integer, got " + value
    OwnerUnavailable(reason) => reason
    LimitReached(limit) =>
      "background job limit reached for this owner (limit: " +
      limit.to_string() +
      "); use job_kill to stop an unneeded job, wait for it to finish, then retry"
    UnknownJob(id) => "unknown job " + id
    ForeignJob(id) => "job " + id + " belongs to another session"
    StillLive(id) =>
      "job " +
      id +
      " is still live; kill it and wait for settlement before removing it"
    InvalidArgument(reason) => reason
    Session(reason) => reason
  }
}

///|
pub impl Show for JobsError with fn output(self, logger) {
  logger.write_string(self.message())
}

///|
/// The durable registration event type.
/// Source: `types.ts:59` `'job/registered'`.
pub let registered_event : String = "job/registered"

///|
/// The durable settlement event type.
/// Source: `types.ts:64` `'job/settled'`.
pub let settled_event : String = "job/settled"

///|
/// The durable `job/registered` payload.
/// Source: `types.ts:24` `JobRegisteredData`.
pub(all) struct JobRegisteredData {
  /// Unique execution id.
  job_id : JobId
  /// Original owner.
  owner : @session.SessionId
  /// Producer kind.
  kind : String
  /// Producer-supplied label.
  label : String
  /// Unix epoch milliseconds when registration committed.
  started_at : Int64
  /// Creating tool invocation, when the producer was called through a tool.
  tool_call : JobToolCall?
} derive(Eq, @debug.Debug)

///|
/// The durable `job/settled` payload.
/// Source: `types.ts:40` `JobSettledData`.
pub(all) struct JobSettledData {
  /// The registration facts.
  registered : JobRegisteredData
  /// Unix epoch milliseconds when the terminal record committed.
  finished_at : Int64
  /// The recorded terminal outcome.
  status : JobStatus
  /// Source of the termination request, or producer completion.
  cause : JobSettleCause
  /// True when the producer reported; false for rejection or forced failure.
  producer_reported : Bool
  /// Terminal reason, including a recorded kill reason when applicable.
  detail : String?
} derive(Eq, @debug.Debug)

///|
/// Serialize one registration record to its durable payload.
pub fn job_registered_to_json(data : JobRegisteredData) -> Json {
  let fields : Map[String, Json] = Map([])
  fields["jobId"] = Json::string(data.job_id.value)
  fields["owner"] = Json::string(data.owner.value)
  fields["kind"] = Json::string(data.kind)
  fields["label"] = Json::string(data.label)
  fields["startedAt"] = Json::number(data.started_at.to_double())
  match data.tool_call {
    Some(call) =>
      fields["toolCall"] = Json::object({
        "callId": Json::string(call.call_id.value),
        "rootCallId": Json::string(call.root_call_id.value),
      })
    None => ()
  }
  Json::object(fields)
}

///|
/// Serialize one settlement record to its durable payload.
pub fn job_settled_to_json(data : JobSettledData) -> Json {
  let fields : Map[String, Json] = Map([])
  for
    key, value in (match job_registered_to_json(data.registered) {
      Object(entries) => entries
      _ => Map([])
    }) {
    fields[key] = value
  }
  fields["finishedAt"] = Json::number(data.finished_at.to_double())
  fields["status"] = Json::string(data.status.name())
  fields["cause"] = Json::string(data.cause.name())
  fields["producerReported"] = Json::boolean(data.producer_reported)
  match data.detail {
    Some(detail) => fields["detail"] = Json::string(detail)
    None => ()
  }
  Json::object(fields)
}
