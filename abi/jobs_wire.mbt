// Background jobs: the real-process backing for the job registry. The
// registry, the job_* tools, and the completion notices are already ported
// (jobs/, tool-jobs/); this file wires them to the host: `job_spawn` starts a
// detached process, the per-source read closures poll `job_read` (settling
// the job when the host reports an exit — the sync model's stand-in for the
// reference's async done promise), and `job_kill` forwards cancellation.
//
// Deviation: settlement surfaces on the next read (job_output) rather than
// pushing a notification the moment the process exits; the completion notice
// lands with whichever turn performs that read.

///|
fn job_exec_raw(io : HostIo, fields : Map[String, Json]) -> Json raise {
  let raw = (io.exec)(Json::object(fields).stringify())
  match @json.parse(raw) {
    Object(entries) =>
      match entries.get("ok") {
        Some(True) =>
          match entries.get("data") {
            Some(data) => data
            _ => fail("job op response missing data")
          }
        _ =>
          match entries.get("error") {
            Some(String(message)) => fail(message)
            _ => fail("job op response failed")
          }
      }
    _ => fail("job op response is not an object")
  }
}

///|
/// Start one background bash job for the calling agent and return the
/// reference's `started background job <id>` line. Either stream's first
/// exit-observing read settles the job; the cancel hook kills the process and
/// settles immediately.
fn job_start_bash_background(
  io : HostIo,
  agents : @agent.AgentRegistry[HostService],
  jobs : @jobs.LocalJobRegistry[HostService],
  exec : @tools.ToolRunContext,
  command : String,
) -> String raise {
  let agent = match exec.agent {
    Some(scope) => local_agent_of_scope(agents, scope)
    None => None
  }
  let agent = match agent {
    Some(agent) => agent
    None => fail("background jobs require the live calling agent")
  }
  let cwd = local_session_cwd(agents, exec.agent)
  let spawn_fields : Map[String, Json] = Map::new()
  spawn_fields["op"] = Json::string("job_spawn")
  spawn_fields["command"] = Json::string(command)
  spawn_fields["cwd"] = Json::string(cwd)
  let spawn_data = job_exec_raw(io, spawn_fields)
  let job_id = field_string(spawn_data, "jobId").unwrap_or("")
  let handle_cell : Ref[@jobs.JobHandle?] = Ref(None)
  let settled : Ref[Bool] = Ref(false)
  fn make_source(channel : String) -> @jobs.JobOutputSource {
    {
      channel: match channel {
        "stderr" => Some(@jobs.Stderr)
        _ => Some(@jobs.Stdout)
      },
      read: fn(from) {
        let fields : Map[String, Json] = Map::new()
        fields["op"] = Json::string("job_read")
        fields["jobId"] = Json::string(job_id)
        fields["channel"] = Json::string(channel)
        fields["from"] = Json::number(from.to_double())
        let data = job_exec_raw(io, fields) catch {
          error => return Err("job read failed: \{@llm.error_chain(error)}")
        }
        let text = field_string(data, "text").unwrap_or("")
        let next_offset = field_int(data, "nextOffset").unwrap_or(from)
        let lossy = field_bool(data, "lossy")
        if field_bool(data, "exited") && !settled.val {
          settled.val = true
          match handle_cell.val {
            Some(handle) => {
              let exit_code = field_int(data, "exitCode").unwrap_or(-1)
              let signal = field_string(data, "signal").unwrap_or("")
              let outcome : @jobs.JobOutcome = if signal != "" {
                @jobs.JobOutcome::{
                  status: @jobs.Killed,
                  detail: Some("killed by signal: \{signal}"),
                  exit_code: None,
                  result: None,
                }
              } else if exit_code == 0 {
                @jobs.JobOutcome::{
                  status: @jobs.Completed,
                  detail: Some("exit code: 0"),
                  exit_code: Some(exit_code),
                  result: None,
                }
              } else {
                @jobs.JobOutcome::{
                  status: @jobs.Failed,
                  detail: Some("exit code: \{exit_code}"),
                  exit_code: Some(exit_code),
                  result: None,
                }
              }
              (handle.settle)(outcome)
            }
            None => ()
          }
        }
        Ok({ text, next_offset, lossy, spill_path: None, })
      },
    }
  }
  let spec : @jobs.JobSpec = {
    kind: "bash",
    label: command,
    owner: Some(agent.id()),
    tool_call: Some({ call_id: exec.call_id, root_call_id: exec.root_call_id, }),
    output_limit_bytes: None,
    output: [make_source("stdout"), make_source("stderr")],
    run: fn(handle) {
      handle_cell.val = Some(handle)
      let hooks : @jobs.JobHooks = {
        cancel: fn(reason) {
          let kill_fields : Map[String, Json] = Map::new()
          kill_fields["op"] = Json::string("job_kill")
          kill_fields["jobId"] = Json::string(job_id)
          let _ = job_exec_raw(io, kill_fields)
          if !settled.val {
            settled.val = true
            (handle.settle)(@jobs.JobOutcome::{
              status: @jobs.Killed,
              detail: Some(reason.unwrap_or("cancelled")),
              exit_code: None,
              result: None,
            })
          }
        },
      }
      hooks
    },
  }
  let started = jobs.start(spec)
  "started background job \{started.value}"
}

///|
/// Register the job tools and completion notices on the pre-built registry.
/// Called once from host_build; the registry itself is built there (it needs
/// the agents/store/ctx locals).
fn mount_jobs(state : HostState) -> Unit raise {
  let registry = state.jobs
  let _ = match
    state.tools.register(
      @tool_jobs.job_output_tool(registry, agents=state.agents),
    ) {
    Ok(_) => ()
    Err(error) => fail("job_output register failed: \{error}")
  }
  let _ = match
    state.tools.register(
      @tool_jobs.job_list_tool(registry, agents=state.agents),
    ) {
    Ok(_) => ()
    Err(error) => fail("job_list register failed: \{error}")
  }
  let _ = match
    state.tools.register(
      @tool_jobs.job_kill_tool(registry, agents=state.agents),
    ) {
    Ok(_) => ()
    Err(error) => fail("job_kill register failed: \{error}")
  }
  let _ = @tool_jobs.install_completion_notices(registry, state.agents)
}
