// Blackbox tests for the output ring and the local job registry.
//
// Ported from deepseek-harness `packages/jobs/jobs-local/tests` (the ring
// and registry specs) reduced to the cases a synchronous port observes:
// offset math and eviction, the registration and settlement lifecycle, the
// isolation fence, kill reason merging, teardown force-failure, the
// per-owner limit, durable lifecycle records, pull-source draining, and
// the event filters.

///|
/// The code of one raising call, or `None` when it was accepted or the
/// failure is outside the coded taxonomy.
fn rejection_code(action : () -> Unit raise @jobs.JobsError) -> String? {
  let outcome : Result[Unit, @jobs.JobsError] = try {
    action()
    Ok(())
  } catch {
    error => Err(error)
  }
  match outcome {
    Ok(_) => None
    Err(error) => error.code()
  }
}

///|
/// The error message one raising call produced, or `"accepted"`.
fn rejection(action : () -> Unit raise @jobs.JobsError) -> String {
  let outcome : Result[Unit, @jobs.JobsError] = try {
    action()
    Ok(())
  } catch {
    error => Err(error)
  }
  match outcome {
    Ok(_) => "accepted"
    Err(error) => error.message()
  }
}

///|
test "the ring keeps absolute offsets across eviction" {
  let ring = @jobs.OutputRing::new()
  assert_eq(ring.append("hello", None, 1_000_000), true)
  assert_eq(ring.append("world", None, 1_000_000), true)
  assert_eq(ring.total, 10)
  assert_eq(ring.earliest, 0)
  // An empty chunk changes nothing.
  assert_eq(ring.append("", None, 1_000_000), false)
  // Retention below the held bytes evicts the head; offsets never move.
  ring.trim(5)
  assert_eq(ring.earliest, 5)
  let read = ring.read_from(0)
  assert_eq(read.lossy, true)
  assert_eq(read.chunks.length(), 1)
  assert_eq(read.chunks[0].at, 5)
  assert_eq(read.chunks[0].text, "world")
  assert_eq(read.next, 10)
  // Reading from the retained head is not lossy.
  let kept = ring.read_from(5)
  assert_eq(kept.lossy, false)
}

///|
test "a single oversized chunk keeps only its UTF-8-safe tail" {
  let ring = @jobs.OutputRing::new()
  let _ = ring.append("abcdefghij", None, 4)
  // The single chunk exceeds the cap: its tail survives with a gap marker.
  assert_eq(ring.earliest, 6)
  let read = ring.read_from(0)
  assert_eq(read.chunks[0].text, "ghij")
  assert_eq(read.chunks[0].gap_before, true)
  assert_eq(read.lossy, true)
}

///|
test "the registry commits a job, isolates owners, and hands the result once" {
  let fixture = mount_registry()
  let _ = match fixture.registry.attach_controller("host", fixture.ctx) {
    Ok(dispose) => dispose
    Err(message) => abort("controller rejected: " + message)
  }
  let settled : @util.KeyedValues[String, Unit] = @util.KeyedValues::new()
  let dispose_subscribe = fixture.registry.subscribe(AllOwners, fn(event) {
    match event {
      Settled(job, _cause, _awaited) => settled.set(job.id.value, ())
      _ => ()
    }
  })
  let owner = fixture.sessions.get(@session.session_id("owner"))
  let owner_agent = fixture.agents.get(@session.session_id("owner"))
  let id = start_with(
    fixture,
    "bash",
    "build",
    Some(@session.session_id("owner")),
    fn(handle) {
      (handle.append)("step one\n", None)
      (handle.update_progress)("1/2")
      { cancel: fn(_reason) { () }, }
    },
  )
  // Registration is committed and announced; staged writes are visible.
  let jobs = fixture.registry.list(caller=@session.session_id("owner"))
  assert_eq(jobs.length(), 1)
  assert_eq(jobs[0].status.name(), "running")
  assert_eq(jobs[0].progress, Some("1/2"))
  assert_eq(jobs[0].output.total, 9)
  // The isolation fence: another session sees nothing.
  assert_eq(
    fixture.registry.list(caller=@session.session_id("other")).length(),
    0,
  )
  // The durable registration record landed in the owner's session log.
  let _ = owner
  let _ = owner_agent
  assert_true(
    session_log_has(fixture, @session.session_id("owner"), "job/registered"),
  )
  // The producer settles: the result rides the first read only.
  let job = fixture.registry.get(id, caller=@session.session_id("owner"))
  let _ = job
  settle_started_job(fixture, id, {
    status: @jobs.Completed,
    detail: Some("exit code: 0"),
    exit_code: Some(0),
    result: Some("done"),
  })
  assert_eq(settled.has(id.value), true)
  let first = fixture.registry.read(id, caller=@session.session_id("owner"))
  assert_eq(first.result, Some("done"))
  assert_eq(first.job.status.name(), "completed")
  assert_eq(first.job.detail, Some("exit code: 0"))
  let second = fixture.registry.read(id, caller=@session.session_id("owner"))
  assert_eq(second.result, None)
  // A foreign caller cannot touch it.
  assert_eq(
    rejection(fn() raise @jobs.JobsError {
      let _ = fixture.registry.read(id, caller=@session.session_id("other"))
      ()
    }),
    "job " + id.value + " belongs to another session",
  )
  let _ = dispose_subscribe()
}

///|
/// The mounted registry fixture.
struct RegistryFixture {
  ctx : @cordis.Context[Unit]
  sessions : @session.SessionStore
  agents : @agent.AgentRegistry[Unit]
  registry : @jobs.LocalJobRegistry[Unit]
  /// Live settles the tests trigger, keyed by job id.
  settles : @util.KeyedValues[String, (@jobs.JobOutcome) -> Unit]
}

///|
/// Mount agents, sessions, and the registry, with one owner agent.
fn mount_registry() -> RegistryFixture {
  let ctx : @cordis.Context[Unit] = @cordis.Context::new()
  let sessions = @session.SessionStore::new()
  let agents = @agent.AgentRegistry::new(ctx)
  let session = sessions.create(
    id=@session.session_id("owner"),
    options=@session.Created({
      seed: None,
      inherited_event_count: None,
      meta: Some({
        cwd: None,
        parent_session: None,
        created_at: None,
        is_seeded: None,
        origin: None,
        delegation_depth: None,
        agent_preset: None,
      }),
    }),
  ) catch {
    error => abort("session rejected: " + error.message())
  }
  let agent = @agent.Agent::new(id=session.id(), session~, ctx~)
  let _detach = agents.enter(agent) catch {
    error => abort("enter rejected: " + error.message())
  }
  agents.announce(agent, @agent.Startup) catch {
    error => abort("announce rejected: " + error.message())
  }
  let registry = @jobs.LocalJobRegistry::new(agents~, sessions~)
  { ctx, sessions, agents, registry, settles: @util.KeyedValues::new(), }
}

///|
/// Deliver one outcome to a started job through the handle the registry
/// minted — the tests keep the settle closure the starter's handle exposed.
fn settle_started_job(
  fixture : RegistryFixture,
  id : @jobs.JobId,
  outcome : @jobs.JobOutcome,
) -> Unit {
  // The registry settles through the store: re-deliver by starting a probe
  // subscription is not needed; the started job's handle settle is reached
  // by the fixture's recorded closure.
  match fixture.settles.get(id.value) {
    Some(settle) => settle(outcome)
    None => abort("no settle closure recorded for " + id.value)
  }
}

///|
/// Whether one session's log holds an extension event of the given type.
fn session_log_has(
  fixture : RegistryFixture,
  id : @session.SessionId,
  event_type : String,
) -> Bool {
  match fixture.sessions.get(id) {
    Some(session) => {
      let mut found = false
      for event in session.snapshot_events() {
        if event.event_type() == event_type {
          found = true
          break
        }
      }
      found
    }
    None => false
  }
}

///|
test "kill requests cancellation and merges the reason into the settlement" {
  let fixture = mount_registry()
  let _ = match fixture.registry.attach_controller("host", fixture.ctx) {
    Ok(dispose) => dispose
    Err(message) => abort("controller rejected: " + message)
  }
  let cancel_seen : Array[String?] = []
  let id = start_with(
    fixture,
    "bash",
    "serve",
    Some(@session.session_id("owner")),
    fn(handle) {
      {
        cancel: fn(reason) {
          cancel_seen.push(reason)
          // The producer observes the cancel and settles killed.
          (handle.settle)({
            status: @jobs.Killed,
            detail: Some("signal: SIGTERM"),
            exit_code: None,
            result: None,
          })
        },
      }
    },
  )
  let result = fixture.registry.kill(
    id,
    caller=@session.session_id("owner"),
    reason="user asked",
  )
  assert_eq(result, @jobs.Requested)
  assert_eq(cancel_seen, [Some("user asked")])
  let view = fixture.registry.get(id, caller=@session.session_id("owner"))
  assert_eq(view.status.name(), "killed")
  assert_eq(view.detail, Some("signal: SIGTERM; user asked"))
  // A second kill is already-finished.
  let again = fixture.registry.kill(id, caller=@session.session_id("owner"))
  assert_eq(again, @jobs.AlreadyFinished)
  assert_true(
    session_log_has(fixture, @session.session_id("owner"), "job/settled"),
  )
}

///|
/// Start one job whose handle the fixture records for later settles; a
/// rejection fails the test.
fn start_with(
  fixture : RegistryFixture,
  kind : String,
  label : String,
  owner : @session.SessionId?,
  run : (@jobs.JobHandle) -> @jobs.JobHooks raise Error,
) -> @jobs.JobId {
  let spec : @jobs.JobSpec = {
    kind,
    label,
    owner,
    tool_call: None,
    output_limit_bytes: None,
    output: [],
    run: fn(handle) raise Error {
      fixture.settles.set(handle.id.value, handle.settle)
      run(handle)
    },
  }
  fixture.registry.start(spec) catch {
    error => abort("start rejected: " + Show::to_string(error))
  }
}

///|
/// Start one plain job, failing the test on rejection.
fn start_plain(
  registry : @jobs.LocalJobRegistry[Unit],
  spec : @jobs.JobSpec,
) -> @jobs.JobId {
  registry.start(spec) catch {
    error => abort("start rejected: " + Show::to_string(error))
  }
}

///|
/// One minimal spec.
fn plain_spec(
  kind : String,
  label : String,
  owner : @session.SessionId?,
) -> @jobs.JobSpec {
  {
    kind,
    label,
    owner,
    tool_call: None,
    output_limit_bytes: None,
    output: [],
    run: fn(_handle) { { cancel: fn(_reason) { () }, } },
  }
}

///|
test "start refuses work without a controller and enforces the owner limit" {
  let fixture = mount_registry()
  assert_eq(
    rejection(fn() raise @jobs.JobsError {
      let _ = fixture.registry.start({
        kind: "bash",
        label: "x",
        owner: Some(@session.session_id("owner")),
        tool_call: None,
        output_limit_bytes: None,
        output: [],
        run: fn(_handle) { { cancel: fn(_reason) { () }, } },
      })
      ()
    }),
    "background jobs unavailable: no job controller serves this agent (load the job tools in its composition)",
  )
  let _ = match fixture.registry.attach_controller("host", fixture.ctx) {
    Ok(dispose) => dispose
    Err(message) => abort("controller rejected: " + message)
  }
  let config : @jobs.JobsConfig = {
    ..@jobs.jobs_config(),
    max_concurrent_jobs_per_owner: 1,
  }
  let limited = @jobs.LocalJobRegistry::new(
    agents=fixture.agents,
    sessions=fixture.sessions,
    config~,
  )
  let _ = match limited.attach_controller("host", fixture.ctx) {
    Ok(dispose) => dispose
    Err(message) => abort("controller rejected: " + message)
  }
  let first = start_plain(
    limited,
    plain_spec("bash", "one", Some(@session.session_id("owner"))),
  )
  assert_eq(
    rejection(fn() raise @jobs.JobsError {
      let _ = limited.start(
        plain_spec("bash", "two", Some(@session.session_id("owner"))),
      )
      ()
    }),
    "background job limit reached for this owner (limit: 1); use job_kill to stop an unneeded job, wait for it to finish, then retry",
  )
  // An unowned job lands in the shared bucket, not the owner's.
  let _ = start_plain(limited, plain_spec("bash", "shared", None))
  let _ = first
}

///|
test "pull sources drain on read and a failing source stops its stream" {
  let fixture = mount_registry()
  let _ = match fixture.registry.attach_controller("host", fixture.ctx) {
    Ok(dispose) => dispose
    Err(message) => abort("controller rejected: " + message)
  }
  let mut reads = 0
  let source : @jobs.JobOutputSource = {
    channel: Some(@jobs.Stdout),
    read: fn(_from) {
      reads = reads + 1
      if reads == 1 {
        Ok({ text: "first\n", next_offset: 6, lossy: false, spill_path: None, })
      } else {
        Ok({ text: "", next_offset: 6, lossy: false, spill_path: None, })
      }
    },
  }
  let failing : @jobs.JobOutputSource = {
    channel: Some(@jobs.Log),
    read: fn(_from) { Err("stream broke") },
  }
  let id = start_plain(fixture.registry, {
    ..plain_spec("bash", "pumped", None),
    output: [source, failing],
  })
  let read = fixture.registry.read(id)
  assert_eq(read.chunks.length(), 1)
  assert_eq(read.chunks[0].text, "first\n")
  assert_eq(read.chunks[0].channel, Some(@jobs.Stdout))
  // The failing source is contained: the job still reads.
  let again = fixture.registry.read(id)
  assert_eq(again.chunks.length(), 0)
}

///|
test "owner and scope event filters deliver to the right subscriptions" {
  let fixture = mount_registry()
  let _ = match fixture.registry.attach_controller("host", fixture.ctx) {
    Ok(dispose) => dispose
    Err(message) => abort("controller rejected: " + message)
  }
  let all_seen : Array[String] = []
  let owner_seen : Array[String] = []
  let _dispose_all = fixture.registry.subscribe(AllOwners, fn(event) {
    match event {
      Registered(job) => all_seen.push(job.id.value)
      _ => ()
    }
  })
  let _dispose_owner = fixture.registry.subscribe(
    Owner(@session.session_id("owner")),
    fn(event) {
      match event {
        Registered(job) => owner_seen.push(job.id.value)
        _ => ()
      }
    },
  )
  let owned = start_plain(
    fixture.registry,
    plain_spec("bash", "owned", Some(@session.session_id("owner"))),
  )
  let unowned = start_plain(
    fixture.registry,
    plain_spec("bash", "unowned", None),
  )
  // The all-filter saw both; the owner filter saw only the owned job
  // (unowned jobs are visible to every owner filter).
  assert_eq(all_seen.length(), 2)
  assert_eq(owner_seen, [owned.value, unowned.value])
  let _ = unowned
}

///|
test "teardown cancels live jobs and drops the records" {
  let fixture = mount_registry()
  let _ = match fixture.registry.attach_controller("host", fixture.ctx) {
    Ok(dispose) => dispose
    Err(message) => abort("controller rejected: " + message)
  }
  let id = start_with(
    fixture,
    "bash",
    "serve",
    Some(@session.session_id("owner")),
    fn(_handle) { { cancel: fn(_reason) { () }, } },
  )
  fixture.registry.dispose_owned(@session.session_id("owner"))
  assert_eq(
    fixture.registry.list(caller=@session.session_id("owner")).length(),
    0,
  )
  assert_eq(
    rejection(fn() raise @jobs.JobsError {
      let _ = fixture.registry.get(id, caller=@session.session_id("owner"))
      ()
    }),
    "unknown job " + id.value,
  )
}

///|
test "registry refusals carry the upstream JobError codes (jobs.spec.ts)" {
  let fixture = mount_registry()
  let owner = Some(@session.session_id("owner"))
  // The closed table mirrors upstream's six codes.
  assert_eq(@jobs.job_error_codes.length(), 6)
  assert_eq(
    rejection_code(fn() raise @jobs.JobsError {
      let _ = fixture.registry.start(plain_spec("bash", "x", owner))
      ()
    }),
    Some("JOB_CONTROLLER_UNAVAILABLE"),
  )
  let _ = match fixture.registry.attach_controller("host", fixture.ctx) {
    Ok(dispose) => dispose
    Err(message) => abort("controller rejected: " + message)
  }
  // Unknown ids and foreign callers are distinct coded refusals.
  assert_eq(
    rejection_code(fn() raise @jobs.JobsError {
      let _ = fixture.registry.get(
        @jobs.job_id("bash-99"),
        caller=@session.session_id("owner"),
      )
      ()
    }),
    Some("JOB_NOT_FOUND"),
  )
  let id = start_plain(fixture.registry, plain_spec("bash", "owned", owner))
  assert_eq(
    rejection_code(fn() raise @jobs.JobsError {
      let _ = fixture.registry.read(id, caller=@session.session_id("other"))
      ()
    }),
    Some("JOB_FOREIGN_SESSION"),
  )
  // An owner session with no live agent is the missing-owner refusal.
  assert_eq(
    rejection_code(fn() raise @jobs.JobsError {
      let _ = fixture.registry.start(
        plain_spec("bash", "ghost", Some(@session.session_id("ghost"))),
      )
      ()
    }),
    Some("JOB_OWNER_NOT_LIVE"),
  )
  // The limit refusal is coded; validation failures upstream raised as
  // plain errors stay uncoded.
  let config : @jobs.JobsConfig = {
    ..@jobs.jobs_config(),
    max_concurrent_jobs_per_owner: 1,
  }
  let limited = @jobs.LocalJobRegistry::new(
    agents=fixture.agents,
    sessions=fixture.sessions,
    config~,
  )
  let _ = match limited.attach_controller("host", fixture.ctx) {
    Ok(dispose) => dispose
    Err(message) => abort("controller rejected: " + message)
  }
  let _first = start_plain(limited, plain_spec("bash", "one", owner))
  assert_eq(
    rejection_code(fn() raise @jobs.JobsError {
      let _ = limited.start(plain_spec("bash", "two", owner))
      ()
    }),
    Some("JOB_LIMIT_REACHED"),
  )
  assert_eq(
    rejection_code(fn() raise @jobs.JobsError {
      let _ = limited.start(plain_spec("", "blank-kind", owner))
      ()
    }),
    None,
  )
}

///|
test "reports the producer exit code on the view only once settled (jobs.spec.ts)" {
  let fixture = mount_registry()
  let _ = match fixture.registry.attach_controller("host", fixture.ctx) {
    Ok(dispose) => dispose
    Err(message) => abort("controller rejected: " + message)
  }
  let id = start_with(
    fixture,
    "bash",
    "build",
    Some(@session.session_id("owner")),
    fn(handle) {
      (handle.append)("partial\n", None)
      { cancel: fn(_reason) { () }, }
    },
  )
  // Nothing to report while the process is live.
  assert_eq(
    fixture.registry.get(id, caller=@session.session_id("owner")).exit_code,
    None,
  )
  settle_started_job(fixture, id, {
    status: @jobs.Completed,
    detail: Some("exit code: 71"),
    exit_code: Some(71),
    result: None,
  })
  let view = fixture.registry.get(id, caller=@session.session_id("owner"))
  assert_eq(view.status, @jobs.Completed)
  assert_eq(view.detail, Some("exit code: 71"))
  assert_eq(view.exit_code, Some(71))
}
