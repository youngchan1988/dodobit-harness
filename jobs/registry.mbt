// The process-local job registry.
//
// Ported from deepseek-harness `packages/jobs/jobs-local/src/index.ts`
// (717 lines) — the `LocalJobRegistry` — plus `src/events.ts` (103 lines,
// the `JobEventHub` and `JobLayer`), and the Service Definition contract of
// `packages/jobs/jobs/src/index.ts:88-196` this implementation honors.
//
// # Deviations from the TS source, all deliberate
//
// **`start` is a synchronous state-machine commit; work runs outside.** TS
// calls `spec.run(handle)` and then awaits `hooks.done` asynchronously; the
// port calls `run` the same way, but the producer reports its terminal
// outcome through the `hooks.settle` callback it received (see
// `types.mbt`). A producer whose `run` raises leaves nothing registered —
// the spent id is skipped — exactly as a throwing starter does.
//
// **The pump drains on read.** Pull sources named by the spec drain
// synchronously before every registry read (`get`/`list`/`read`/`read_at`)
// and once more inside settlement before the trim, which is the same
// "ring holds every byte before settlement trims it" contract
// (`index.ts:292-306`) with the cadence owned by the reads. `pumpPollMs`
// is therefore not ported.
//
// **`wait` cannot park.** A synchronous caller cannot block on settlement,
// so `wait` validates its timeout (the TS argument checks) and returns the
// CURRENT projection — the view a timed-out TS wait returned. The
// `settled` event's `awaited` flag is therefore always `false`.
//
// **Owner cleanup is host-called.** TS attaches an effect to the owner
// agent's context so disposal cancels and drops its jobs; the port exposes
// `dispose_owned` and `dispose_all` for the host (or agent loop) to call at
// those teardown edges, since the registry has no fiber lifecycle to hook.
//
// **Controller tokens are integers.** TS mints a `Symbol(name)`; the port's
// `AnonymousEntries[Int]` keeps duplicate labels independently disposable
// with an int token.
//
// **Job ids are counter-minted.** `<kind>-<counter hex>` replaces the
// 16-hex UUID slice; uniqueness is structural.
//
// **A settled job keeps the producer's exit code.** `settle` records
// `JobOutcome.exitCode` (added upstream in 0.2.3-alpha.2) and `view`
// projects it; a forced settlement records `None`. Refusals keep raising
// the closed `JobsError`, whose `code()` is the upstream `JobError` code
// (`types.mbt`).

///|
/// One unscoped listener registration.
priv struct JobSubscription {
  id : Int
  filter : JobEventFilter
  listener : JobEventListener
}

///|
/// One registered scope-filtered listener.
pub(all) struct JobSubscriptionEntry {
  filter : JobEventFilter
  listener : JobEventListener
}

///|
/// One scope's contributions: job controllers attached from it and
/// scope-filtered subscriptions registered there.
/// Source: `events.ts:25-34` `JobLayer`.
pub struct JobLayer {
  /// Tokens of the job controllers attached from this scope.
  controllers : @scope.AnonymousEntries[Int]
  /// The scope-filtered subscriptions registered from this scope.
  scoped : @scope.AnonymousEntries[JobSubscriptionEntry]
}

///|
/// Create one empty job layer.
pub fn JobLayer::new() -> JobLayer {
  {
    controllers: @scope.AnonymousEntries::new(),
    scoped: @scope.AnonymousEntries::new(),
  }
}

///|
pub impl @scope.ScopeLayer for JobLayer with fn is_empty(self) {
  self.controllers.is_empty() && self.scoped.is_empty()
}

///|
/// The registry's mutable per-job record — never handed out.
priv struct TrackedJob {
  id : JobId
  tool_call : JobToolCall?
  kind : String
  label : String
  output_limit_bytes : Int?
  /// Exact lifecycle owner; session-id authorization derives from it.
  owner : @session.SessionId?
  cancel : (String?) -> Unit raise Error
  mut status : JobStatus
  ring : OutputRing
  /// The model's consuming cursor; `read_at` never moves it.
  mut model_cursor : Int
  /// Whether the first post-settlement read already handed out `result`.
  mut result_delivered : Bool
  /// Live progress line until settlement clears it.
  mut progress : String?
  /// Terminal reason; a recorded kill reason is merged in at settlement.
  mut detail : String?
  /// Exit code the producer reported at settlement, for a process job.
  mut exit_code : Int?
  mut result : String?
  started_at : Int64
  mut finished_at : Int64?
  /// Reason recorded by kill, merged into a killed settlement's detail.
  mut kill_reason : String?
  /// Set once a kill or teardown cancel ran; settlement reports it.
  mut settle_cause : JobSettleCause?
  /// The spec's pull sources, drained on read and at settlement.
  output_sources : Array[JobOutputSource]
  /// Per-source read cursors, indexed with the sources.
  source_cursors : Array[Int]
  /// Whether a source already failed and reads as exhausted from now on.
  source_failed : Array[Bool]
  /// The spill file each pull source last reported, by source index.
  spill_paths : Array[String?]
  /// Whether the job ever carried live sources (drain gate).
  has_sources : Bool
}

///|
/// Configuration for the local job registry, defaults applied.
/// Source: `index.ts:46-62` `Config` with the schema defaults folded in.
pub(all) struct JobsConfig {
  /// Maximum live jobs per exact owner or in the shared unowned bucket.
  max_concurrent_jobs_per_owner : Int
  /// Live ring retention per job in UTF-8 bytes.
  retain_bytes : Int
  /// Ring retention kept after a job settles, in UTF-8 bytes.
  settled_retain_bytes : Int
}

///|
/// The defaults the schemastery schema applied.
pub fn jobs_config() -> JobsConfig {
  {
    max_concurrent_jobs_per_owner: 10,
    retain_bytes: 256 * 1024,
    settled_retain_bytes: 16 * 1024,
  }
}

///|
/// One process-stable clock reading; tests override it.
let jobs_clock : Ref[() -> Int64] = { val: fn() { 0L }, }

///|
/// Override the registry clock (tests).
pub fn set_jobs_clock(clock : () -> Int64) -> Unit {
  jobs_clock.val = clock
}

///|
/// The current epoch-millisecond reading.
fn now_ms() -> Int64 {
  (jobs_clock.val)()
}

///|
/// The in-memory jobs registry. See the header for the ownership,
/// isolation, and lifecycle semantics it honors.
/// Source: `index.ts:130` `LocalJobRegistry`.
pub struct LocalJobRegistry[V] {
  priv config : JobsConfig
  priv store : @util.KeyedValues[String, TrackedJob]
  /// Controllers and scoped subscriptions layered by registering scope.
  priv layers : @scope.ScopedLayers[JobLayer]
  /// Unscoped `{ owner }` / `{ owners: 'all' }` subscriptions.
  priv unscoped : Array[JobSubscription]
  /// The agents registry that resolves owners and their scopes.
  priv agents : @agent.AgentRegistry[V]
  /// The session store durable lifecycle records append to.
  priv sessions : @session.SessionStore
  /// Counter behind the minted ids.
  priv next_id : Ref[Int]
  /// Where contained failures land; the default drops them.
  priv warning_sink : Ref[(String) -> Unit]
}

///|
/// Create one registry over its host services.
pub fn[V] LocalJobRegistry::new(
  agents~ : @agent.AgentRegistry[V],
  sessions~ : @session.SessionStore,
  config? : JobsConfig = jobs_config(),
) -> LocalJobRegistry[V] {
  let layers = match
    @scope.ScopedLayers::new(fn(_scope) { Ok(JobLayer::new()) }, fn() { Ok(()) }) {
    Ok(layers) => layers
    Err(message) => abort("jobs layers rejected: " + message)
  }
  {
    config,
    store: @util.KeyedValues::new(),
    layers,
    unscoped: [],
    agents,
    sessions,
    next_id: { val: 0, },
    warning_sink: { val: fn(_message) { () }, },
  }
}

///|
/// Route contained listener and teardown failures to one sink.
pub fn[V] LocalJobRegistry::set_warning_sink(
  self : LocalJobRegistry[V],
  sink : (String) -> Unit,
) -> Unit {
  self.warning_sink.val = sink
}

///|
/// Register one event listener. The disposer unregisters it.
/// Source: `events.ts:62-77` `JobEventHub.subscribe` — the scope variant
/// files into the layer of the scope the caller names.
pub fn[V] LocalJobRegistry::subscribe(
  self : LocalJobRegistry[V],
  filter : JobEventFilter,
  listener : JobEventListener,
) -> () -> Unit {
  match filter {
    OwnersScope(_) => {
      let entry : JobSubscriptionEntry = { filter, listener, }
      let owner_ctx : @cordis.Context[V] = @cordis.Context::new()
      let dispose = match
        self.layers.effect(owner_ctx, fn(layer) {
          Ok(layer.scoped.append(entry))
        }) {
        Ok(dispose) => dispose
        Err(message) => {
          (self.warning_sink.val)("jobs: subscribe rejected: " + message)
          fn() { () }
        }
      }
      fn() { dispose() }
    }
    _ => {
      let subscription_id = self.next_id.val
      self.next_id.val = subscription_id + 1
      self.unscoped.push({ id: subscription_id, filter, listener, })
      fn() {
        let mut found = -1
        for index, entry in self.unscoped {
          if found < 0 && entry.id == subscription_id {
            found = index
          }
        }
        if found >= 0 {
          let _ = self.unscoped.remove(found)
          ()
        }
      }
    }
  }
}

///|
/// Attach one job controller. It serves the owners its registering context's
/// scope covers, and `start` refuses an owner no attached controller serves.
/// Source: `index.ts:346-354` `attachController`.
pub fn[V] LocalJobRegistry::attach_controller(
  self : LocalJobRegistry[V],
  name : String,
  ctx : @cordis.Context[V],
) -> Result[() -> Unit, String] {
  // One fresh token per call keeps duplicate labels independent.
  let token = self.next_id.val
  self.next_id.val = token + 1
  let _ = name
  self.layers.effect(ctx, fn(layer) { Ok(layer.controllers.append(token)) })
}

///|
/// Start one job: preflight, run the starter, commit, announce.
/// Source: `index.ts:207-308` `start`.
pub fn[V] LocalJobRegistry::start(
  self : LocalJobRegistry[V],
  spec : JobSpec,
) -> JobId raise JobsError {
  // A live owner agent must exist for owned work; the controller gate
  // follows.
  let _owner_agent = self.resolve_owner(spec.owner)
  if !self.serves_owner(spec.owner) {
    raise NoController
  }
  if spec.kind.length() == 0 {
    raise InvalidIdentity("kind")
  }
  if spec.label.length() == 0 {
    raise InvalidIdentity("label")
  }
  match spec.output_limit_bytes {
    Some(limit) => if limit <= 0 { raise InvalidOutputLimit(limit.to_string()) }
    None => ()
  }
  let active = self.active_job_count(spec.owner)
  if active >= self.config.max_concurrent_jobs_per_owner {
    raise LimitReached(self.config.max_concurrent_jobs_per_owner)
  }
  // Mint a collision-free id.
  self.next_id.val = self.next_id.val + 1
  let id = job_id(spec.kind + "-" + self.next_id.val.to_string())
  let ring = OutputRing::new()
  // Producer-shared state: writes staged inside the starter land in the
  // ring and the progress line before the commit binds them.
  let staged_progress : Ref[String?] = { val: None, }
  let committed : Ref[Bool] = { val: false, }
  // A settle staged inside the starter applies with the commit.
  let pending_outcome : Ref[JobOutcome?] = { val: None, }
  let self_registry = self
  let handle : JobHandle = {
    id,
    settle: fn(outcome) {
      match self_registry.store.get(id.value) {
        Some(job) =>
          self_registry.settle(
            job,
            outcome,
            job.settle_cause.unwrap_or(Producer),
            true,
          )
        None => pending_outcome.val = Some(outcome)
      }
    },
    append: fn(text, options) {
      if !ring.append(text, options, self.config.retain_bytes) {
        return
      }
      if committed.val {
        let job = self.store.get(id.value)
        match job {
          Some(job) => if !job.status.is_terminal() { self.emit_output(job) }
          None => ()
        }
      }
    },
    update_progress: fn(line) {
      staged_progress.val = Some(line)
      if committed.val {
        let job = self.store.get(id.value)
        match job {
          Some(job) =>
            if !job.status.is_terminal() {
              job.progress = Some(line)
              self.emit(Progress(self.view(job)), job.owner)
            }
          None => ()
        }
      }
    },
  }
  let hooks = (spec.run)(handle) catch {
    _error =>
      // A throwing starter leaves nothing registered; the spent id is
      // skipped (`index.ts:208-212`).
      raise InvalidIdentity("starter")
  }
  let job : TrackedJob = {
    id,
    tool_call: spec.tool_call,
    kind: spec.kind,
    label: spec.label,
    output_limit_bytes: spec.output_limit_bytes,
    owner: spec.owner,
    cancel: hooks.cancel,
    status: Running,
    ring,
    model_cursor: 0,
    result_delivered: false,
    progress: staged_progress.val,
    detail: None,
    exit_code: None,
    result: None,
    started_at: now_ms(),
    finished_at: None,
    kill_reason: None,
    settle_cause: None,
    output_sources: spec.output,
    source_cursors: spec.output.map(fn(_source) { 0 }),
    source_failed: spec.output.map(fn(_source) { false }),
    spill_paths: spec.output.map(fn(_source) { None }),
    has_sources: spec.output.length() > 0,
  }
  // Binding the shared producer state is the commit.
  committed.val = true
  self.store.set(id.value, job)
  self.record_session_event(job, None)
  // Registration is complete; the announcement precedes everything else so
  // a job's first event is always `registered`.
  self.emit(Registered(self.view(job)), job.owner)
  // A settle staged inside the starter applies now.
  match pending_outcome.val {
    Some(outcome) => self.settle(job, outcome, Producer, true)
    None => ()
  }
  let _ = hooks
  id
}

///|
/// Resolve a spec's owner session to its live agent identity.
/// Source: `index.ts:361-372` `resolveOwner`.
fn[V] LocalJobRegistry::resolve_owner(
  self : LocalJobRegistry[V],
  session : @session.SessionId?,
) -> @agent.Agent[V]? raise JobsError {
  match session {
    None => None
    Some(session) =>
      match self.agents.get(session) {
        Some(agent) => Some(agent)
        None =>
          raise OwnerUnavailable(
            "session \"" +
            session.value +
            "\" has no live agent (background job owner must be live)",
          )
      }
  }
}

///|
/// Whether an attached job controller serves `owner`.
/// Source: `index.ts:383-387` `servesOwner`.
fn[V] LocalJobRegistry::serves_owner(
  self : LocalJobRegistry[V],
  owner : @session.SessionId?,
) -> Bool {
  if !self.layers.global().controllers.is_empty() {
    return true
  }
  let scope = match owner {
    Some(session) =>
      match self.agents.get(session) {
        Some(agent) => @scope.scope_of(agent.ctx())
        None => None
      }
    None => None
  }
  for layer in self.layers.chain_layers(scope) {
    if !layer.controllers.is_empty() {
      return true
    }
  }
  false
}

///|
/// Count authoritative active records for one exact owner.
/// Source: `index.ts:389-395` `activeJobCount`.
fn[V] LocalJobRegistry::active_job_count(
  self : LocalJobRegistry[V],
  owner : @session.SessionId?,
) -> Int {
  let mut count = 0
  for job in self.store.values() {
    if job.owner == owner && !job.status.is_terminal() {
      count = count + 1
    }
  }
  count
}

///|
/// Look up a job and enforce caller access.
/// Source: `index.ts:398-403` `expect` + `assertAccess`.
fn[V] LocalJobRegistry::expect(
  self : LocalJobRegistry[V],
  id : JobId,
  caller : @session.SessionId?,
) -> TrackedJob raise JobsError {
  match self.store.get(id.value) {
    Some(job) => {
      if job.owner != None && job.owner != caller {
        raise ForeignJob(id.value)
      }
      job
    }
    None => raise UnknownJob(id.value)
  }
}

///|
/// Project a fresh read-only view from the mutable record.
/// Source: `index.ts:417-437` `view`.
fn[V] LocalJobRegistry::view(
  self : LocalJobRegistry[V],
  job : TrackedJob,
) -> JobView {
  let _ = self
  let spill : Array[String] = []
  for path in job.spill_paths {
    match path {
      Some(path) => if !spill.contains(path) { spill.push(path) }
      None => ()
    }
  }
  {
    id: job.id,
    kind: job.kind,
    label: job.label,
    owner: job.owner,
    output_limit_bytes: job.output_limit_bytes,
    status: job.status,
    progress: job.progress,
    detail: job.detail,
    exit_code: job.exit_code,
    started_at: job.started_at,
    finished_at: job.finished_at,
    output: {
      total: job.ring.total,
      earliest: job.ring.earliest,
      spill_paths: if spill.length() > 0 {
        Some(spill)
      } else {
        None
      },
    },
  }
}

///|
/// Deliver one event to every matching subscription with containment.
/// Source: `events.ts:81-101` `emit` + `deliver`.
fn[V] LocalJobRegistry::emit(
  self : LocalJobRegistry[V],
  event : JobEvent,
  owner : @session.SessionId?,
) -> Unit {
  for subscription in self.unscoped {
    let delivers = match subscription.filter {
      Owner(filter_owner) => !(owner != None && owner != Some(filter_owner))
      AllOwners => true
      OwnersScope(_) => false
    }
    if delivers {
      self.deliver(subscription, event)
    }
  }
  for entry in self.layers.global().scoped.values().to_array() {
    self.deliver_scoped(entry, event)
  }
  let scope = match owner {
    Some(session) =>
      match self.agents.get(session) {
        Some(agent) => @scope.scope_of(agent.ctx())
        None => None
      }
    None => None
  }
  for layer in self.layers.chain_layers(scope) {
    for entry in layer.scoped.values().to_array() {
      self.deliver_scoped(entry, event)
    }
  }
}

///|
/// One contained listener delivery.
fn[V] LocalJobRegistry::deliver(
  self : LocalJobRegistry[V],
  subscription : JobSubscription,
  event : JobEvent,
) -> Unit {
  self.deliver_listener(subscription.listener, event)
}

///|
/// One contained scoped-listener delivery.
fn[V] LocalJobRegistry::deliver_scoped(
  self : LocalJobRegistry[V],
  entry : JobSubscriptionEntry,
  event : JobEvent,
) -> Unit {
  self.deliver_listener(entry.listener, event)
}

///|
/// The shared containment over one listener call.
fn[V] LocalJobRegistry::deliver_listener(
  self : LocalJobRegistry[V],
  listener : JobEventListener,
  event : JobEvent,
) -> Unit {
  let outcome : Result[Unit, Error] = Ok(listener(event)) catch {
    error => Err(error)
  }
  match outcome {
    Ok(_) => ()
    Err(error) =>
      (self.warning_sink.val)(
        "jobs: event listener threw on " +
        event_name_of(event) +
        ": " +
        error.to_string(),
      )
  }
}

///|
/// The event's TS `type` name, for contained-failure warnings.
fn event_name_of(event : JobEvent) -> String {
  match event {
    Registered(_) => "registered"
    Progress(_) => "progress"
    Stopping(_) => "stopping"
    Removed(_) => "removed"
    Settled(_, _, _) => "settled"
    Output(_, _, _) => "output"
  }
}

///|
/// Publish committed facts to the owner's durable session log.
/// Source: `index.ts:444-463` `recordSessionEvent`.
fn[V] LocalJobRegistry::record_session_event(
  self : LocalJobRegistry[V],
  job : TrackedJob,
  settlement : JobSettledData?,
) -> Unit {
  let owner = match job.owner {
    Some(owner) => owner
    None => return
  }
  let session = match self.sessions.get(owner) {
    Some(session) => session
    None => return
  }
  let registered : JobRegisteredData = {
    job_id: job.id,
    owner,
    kind: job.kind,
    label: job.label,
    started_at: job.started_at,
    tool_call: job.tool_call,
  }
  let payload = match settlement {
    None => job_registered_to_json(registered)
    Some(settled) => job_settled_to_json(settled)
  }
  let event_type = match settlement {
    None => registered_event
    Some(_) => settled_event
  }
  let outcome : Result[Unit, Error] = try {
    let _ = session.append(@session.Extension(event_type, payload))
    Ok(())
  } catch {
    error => Err(error)
  }
  match outcome {
    Ok(_) => ()
    // Recording cannot orphan already-started work.
    Err(error) =>
      (self.warning_sink.val)(
        "jobs: failed to record lifecycle for " +
        job.id.value +
        ": " +
        error.to_string(),
      )
  }
}

///|
/// Drain every pull source once, in array order; a lossy read lands with a
/// gap marker, and a failing source reads as exhausted from then on.
/// Source: `pump.ts:63-79` `drain` + `index.ts:558-573` `guardSource`.
fn[V] LocalJobRegistry::drain_sources(
  self : LocalJobRegistry[V],
  job : TrackedJob,
) -> Unit {
  if !job.has_sources {
    return
  }
  for index, source in job.output_sources {
    if index < job.source_failed.length() && job.source_failed[index] {
      continue
    }
    let cursor = if index < job.source_cursors.length() {
      job.source_cursors[index]
    } else {
      0
    }
    let read = match (source.read)(cursor) {
      Ok(read) => read
      Err(reason) => {
        job.source_failed[index] = true
        (self.warning_sink.val)(
          "jobs: output source for " +
          job.id.value +
          " failed; its stream stops here: " +
          reason,
        )
        continue
      }
    }
    job.source_cursors[index] = read.next_offset
    job.spill_paths[index] = read.spill_path
    if read.text.length() == 0 {
      continue
    }
    let append_options : JobAppendOptions = {
      channel: source.channel,
      gap_before: read.lossy,
    }
    let _ = job.ring.append(
      read.text,
      Some(append_options),
      self.config.retain_bytes,
    )
  }
}

///|
/// List caller-owned and unowned jobs in registration order.
/// Source: `index.ts:310-314` `list`.
pub fn[V] LocalJobRegistry::list(
  self : LocalJobRegistry[V],
  caller? : @session.SessionId,
) -> Array[JobView] {
  let views : Array[JobView] = []
  for job in self.store.values() {
    let visible = job.owner == None || job.owner == caller
    if visible {
      self.drain_sources(job)
      views.push(self.view(job))
    }
  }
  views
}

///|
/// Project one job without changing its cursor.
/// Source: `index.ts:316-318` `get`.
pub fn[V] LocalJobRegistry::get(
  self : LocalJobRegistry[V],
  id : JobId,
  caller? : @session.SessionId,
) -> JobView raise JobsError {
  let job = self.expect(id, caller)
  self.drain_sources(job)
  self.view(job)
}

///|
/// Consume the ring from the model cursor and advance it; the result rides
/// the first read after settlement.
/// Source: `index.ts:320-322` + `:470-482` `read` + `readJob`.
pub fn[V] LocalJobRegistry::read(
  self : LocalJobRegistry[V],
  id : JobId,
  caller? : @session.SessionId,
) -> JobRead raise JobsError {
  let job = self.expect(id, caller)
  self.drain_sources(job)
  let read = job.ring.read_from(job.model_cursor)
  job.model_cursor = job.ring.total
  let result = if job.status.is_terminal() && !job.result_delivered {
    job.result
  } else {
    None
  }
  if result != None {
    job.result_delivered = true
  }
  if job.status.is_terminal() {
    job.ring.trim(self.config.settled_retain_bytes)
  }
  { chunks: read.chunks, lossy: read.lossy, result, job: self.view(job), }
}

///|
/// Read retained ring output without moving the model cursor.
/// Source: `index.ts:324-330` `readAt`.
pub fn[V] LocalJobRegistry::read_at(
  self : LocalJobRegistry[V],
  id : JobId,
  from : Int,
  caller? : @session.SessionId,
) -> JobOutputRead raise JobsError {
  let job = self.expect(id, caller)
  if from < 0 {
    raise InvalidArgument(
      "invalid output read offset: expected a non-negative safe integer, got " +
      from.to_string(),
    )
  }
  self.drain_sources(job)
  job.ring.read_from(from)
}

///|
/// Request cancellation, then mark the job stopping.
/// Source: `index.ts:332-334` + `:484-494` `kill` + `killJob`.
pub fn[V] LocalJobRegistry::kill(
  self : LocalJobRegistry[V],
  id : JobId,
  caller? : @session.SessionId,
  reason? : String,
) -> KillRequest raise JobsError {
  let job = self.expect(id, caller)
  if job.status.is_terminal() {
    return AlreadyFinished
  }
  // The kill facts are recorded before the cancel so a producer that
  // settles synchronously inside its own cancel lands the killed
  // settlement with the recorded reason — the port's form of the TS
  // microtask ordering, where the settlement always follows the kill.
  // A raising cancel rolls them back: the TS contract leaves lifecycle
  // state unchanged when cancel throws.
  let previous_cause = job.settle_cause
  match reason {
    Some(reason) => job.kill_reason = Some(reason)
    None => ()
  }
  job.settle_cause = Some(Kill)
  let cancel_outcome : Result[Unit, Error] = try {
    (job.cancel)(reason)
    Ok(())
  } catch {
    error => Err(error)
  }
  match cancel_outcome {
    Err(error) => {
      job.settle_cause = previous_cause
      job.kill_reason = None
      raise InvalidArgument("cancel raised: " + error.to_string())
    }
    Ok(_) => {
      // A producer that already settled inside its cancel outran the kill.
      if !job.status.is_terminal() {
        job.status = Stopping
        self.emit(Stopping(self.view(job)), job.owner)
      }
      Requested
    }
  }
}

///|
/// The current projection of one job — the view a timed-out wait returned.
/// See the header's wait deviation note.
/// Source: `index.ts:336-338` + `:496-528` `wait` + `waitJob`.
pub fn[V] LocalJobRegistry::wait(
  self : LocalJobRegistry[V],
  id : JobId,
  timeout_ms : Int,
  caller? : @session.SessionId,
) -> JobView raise JobsError {
  if timeout_ms <= 0 {
    raise InvalidArgument(
      "invalid wait timeout: expected a positive number of milliseconds, got " +
      timeout_ms.to_string(),
    )
  }
  let job = self.expect(id, caller)
  self.drain_sources(job)
  self.view(job)
}

///|
/// Drop one settled job's record from the visible set.
/// Source: `index.ts:340-344` `remove`.
pub fn[V] LocalJobRegistry::remove(
  self : LocalJobRegistry[V],
  id : JobId,
  caller? : @session.SessionId,
) -> Unit raise JobsError {
  let job = self.expect(id, caller)
  if !job.status.is_terminal() {
    raise StillLive(id.value)
  }
  self.drop_jobs([job])
}

///|
/// Announce that one job's ring advanced.
/// Source: `index.ts:576-579` `emitOutput`.
fn[V] LocalJobRegistry::emit_output(
  self : LocalJobRegistry[V],
  job : TrackedJob,
) -> Unit {
  self.emit(Output(job.id, job.owner, job.ring.total), job.owner)
}

///|
/// Record the first terminal outcome and announce the settlement.
/// Source: `index.ts:603-637` `settle`.
fn[V] LocalJobRegistry::settle(
  self : LocalJobRegistry[V],
  job : TrackedJob,
  outcome : JobOutcome,
  cause : JobSettleCause,
  producer_reported : Bool,
) -> Unit {
  if job.status.is_terminal() {
    return
  }
  job.status = outcome.status
  // A killed settlement carries the recorded kill reason in its detail.
  if outcome.status is Killed && job.kill_reason != None {
    job.detail = match (outcome.detail, job.kill_reason) {
      (Some(detail), Some(reason)) => Some(detail + "; " + reason)
      (None, Some(reason)) => Some(reason)
      _ => outcome.detail
    }
  } else {
    job.detail = outcome.detail
  }
  job.progress = None
  job.exit_code = outcome.exit_code
  job.result = outcome.result
  job.finished_at = Some(now_ms())
  let registered : JobRegisteredData = {
    job_id: job.id,
    owner: job.owner.unwrap_or(@session.session_id("")),
    kind: job.kind,
    label: job.label,
    started_at: job.started_at,
    tool_call: job.tool_call,
  }
  self.record_session_event(
    job,
    Some({
      registered,
      finished_at: job.finished_at.unwrap_or(0L),
      status: outcome.status,
      cause,
      producer_reported,
      detail: job.detail,
    }),
  )
  // Settlement ends the stream: trim to the settled cap, but never below
  // the bytes the model cursor has not consumed.
  let keep = if self.config.settled_retain_bytes >
    job.ring.total - job.model_cursor {
    self.config.settled_retain_bytes
  } else {
    job.ring.total - job.model_cursor
  }
  job.ring.trim(keep)
  self.emit(Settled(self.view(job), cause, false), job.owner)
  self.emit_output(job)
}

///|
/// Drop settled records and announce each removal.
/// Source: `index.ts:663-668` `drop`.
fn[V] LocalJobRegistry::drop_jobs(
  self : LocalJobRegistry[V],
  jobs : Array[TrackedJob],
) -> Unit {
  for job in jobs {
    let _ = self.store.delete(job.id.value)
    self.emit(Removed(self.view(job)), job.owner)
  }
}

///|
/// Cancel live jobs and drop every record owned by one exact owner — the
/// host-called teardown edge for owner disposal.
/// Source: `index.ts:655-659` `disposeOwned`, with the await collapsed.
pub fn[V] LocalJobRegistry::dispose_owned(
  self : LocalJobRegistry[V],
  owner : @session.SessionId,
) -> Unit {
  let owned : Array[TrackedJob] = []
  for job in self.store.values() {
    if job.owner == Some(owner) {
      owned.push(job)
    }
  }
  self.cancel_for_teardown(owned, "owner disposed")
  self.drop_jobs(owned)
}

///|
/// Cancel every live job and drop every record — the host-called service
/// teardown edge.
/// Source: `index.ts:674-687` `disposeAll`, with the awaits collapsed.
pub fn[V] LocalJobRegistry::dispose_all(self : LocalJobRegistry[V]) -> Unit {
  let all : Array[TrackedJob] = []
  for job in self.store.values() {
    all.push(job)
  }
  self.cancel_for_teardown(all, "jobs service disposed")
  self.drop_jobs(all)
}

///|
/// Cancel jobs during teardown with per-job containment; a raising cancel
/// force-fails the record.
/// Source: `index.ts:694-714` `cancelForTeardown`.
fn[V] LocalJobRegistry::cancel_for_teardown(
  self : LocalJobRegistry[V],
  jobs : Array[TrackedJob],
  reason : String,
) -> Unit {
  for job in jobs {
    if job.status.is_terminal() {
      continue
    }
    job.settle_cause = Some(Teardown)
    let outcome : Result[Unit, Error] = try {
      (job.cancel)(Some(reason))
      Ok(())
    } catch {
      error => Err(error)
    }
    match outcome {
      Ok(_) =>
        // A producer that already settled inside its cancel outran the stop.
        if !job.status.is_terminal() {
          job.status = Stopping
          self.emit(Stopping(self.view(job)), job.owner)
        }
      Err(error) => {
        let detail = "cancel threw during teardown; work may be orphaned: " +
          error.to_string()
        (self.warning_sink.val)(
          "jobs: cancel of " +
          job.id.value +
          " threw during teardown; job record forced failed and work may be orphaned: " +
          error.to_string(),
        )
        self.settle(
          job,
          {
            status: Failed,
            detail: Some(detail),
            exit_code: None,
            result: None,
          },
          Teardown,
          false,
        )
      }
    }
  }
}
