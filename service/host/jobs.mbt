// Background jobs (local-exec.mjs C5): real detached bash processes behind
// the harness job registry's pull sources. Stream buffers keep the
// reference's absolute-offset coordinates with a 256 KiB live window
// (older bytes drop, `lossy` reports the gap).

///|
/// One output stream's live window: segments with absolute start offsets;
/// older segments drop once the window exceeds JOB_LIVE_BYTES.
pub struct JobStream {
  segments : Array[(Int, String)]
  mut total : Int
  mut earliest : Int
}

///|
fn JobStream::append(self : JobStream, text : String) -> Unit {
  if text == "" {
    return
  }
  self.segments.push((self.total, text))
  self.total += text.length()
  while self.total - self.earliest > JOB_LIVE_BYTES && self.segments.length() > 1 {
    let first = self.segments[0]
    self.earliest = first.0 + first.1.length()
    let _ = self.segments.remove(0)
  }
}

///|
fn JobStream::read(self : JobStream, from : Int) -> (String, Int, Bool) {
  let mut start = from
  let lossy = start < self.earliest
  if lossy {
    start = self.earliest
  }
  let mut text = ""
  for segment in self.segments {
    let end = segment.0 + segment.1.length()
    if end <= start {
      continue
    }
    if segment.0 >= start {
      text = "\{text}\{segment.1}"
    } else {
      text = "\{text}\{segment.1.substring(start=start - segment.0)}"
    }
  }
  (text, self.total, lossy)
}

///|
/// One background job: the process plus its two live streams and exit state.
pub struct Job {
  id : String
  command : String
  proc : @process.Process
  stdout : JobStream
  stderr : JobStream
  mut exit_code : Int?
  mut exit_signal : String
}

///|
pub fn JobStream::new() -> JobStream {
  { segments: [], total: 0, earliest: 0 }
}

///|
pub async fn do_job_spawn(service : Service, req : Json, base : String) -> Json raise {
  let command = json_string(req, "command")
  if command == "" {
    raise Failure("invalid command: expected a non-empty string")
  }
  let workdir = json_string(req, "workdir")
  let cwd = if workdir != "" {
    resolve_path(base, workdir)
  } else {
    base
  }
  let group = match service.group.val {
    Some(group) => group
    None => raise Failure("service group is not initialized")
  }
  service.job_seq = service.job_seq + 1
  let id = "job-\{service.job_seq}"
  let (out_r, out_w) = @process.read_from_process()
  let (err_r, err_w) = @process.read_from_process()
  let proc = @process.spawn(
    group,
    "/bin/bash",
    ["-c", command],
    cwd=cwd,
    stdout=out_w,
    stderr=err_w,
    no_wait=true,
  )
  let job : Job = {
    id,
    command,
    proc,
    stdout: JobStream::new(),
    stderr: JobStream::new(),
    exit_code: None,
    exit_signal: "",
  }
  service.jobs[id] = job
  group.spawn_bg(no_wait=true) <| () => {
    job_collect(job, out_r, fn(j, text) { j.stdout.append(text) })
  }
  group.spawn_bg(no_wait=true) <| () => {
    job_collect(job, err_r, fn(j, text) { j.stderr.append(text) })
  }
  group.spawn_bg(no_wait=true) <| () => {
    let _code = proc.wait()
    job.exit_code = Some(_code)
  }
  ok_envelope(Json::object({ "jobId": Json::string(id), "cwd": Json::string(cwd) }))
}

///|
async fn job_collect(
  job : Job,
  reader : &@io.Reader,
  append : (Job, String) -> Unit,
) -> Unit {
  while true {
    let chunk = reader.read_some(max_len=8192)
    match chunk {
      None => return
      Some(bytes) => append(job, @utf8.decode_lossy(bytes.clamped_view()))
    }
  }
}

///|
fn do_job_read(service : Service, req : Json) -> Json raise {
  let job_id = json_string(req, "jobId")
  let job = match service.jobs.get(job_id) {
    Some(job) => job
    None => raise Failure("unknown job: \{job_id}")
  }
  let channel = json_string(req, "channel")
  let from = json_int(req, "from", 0).max(0)
  let (text, next_offset, lossy) = if channel == "stderr" {
    job.stderr.read(from)
  } else {
    job.stdout.read(from)
  }
  ok_envelope(
    Json::object({
      "text": Json::string(text),
      "nextOffset": Json::number(next_offset.to_double()),
      "lossy": Json::boolean(lossy),
      "exited": Json::boolean(job.exit_code is Some(_)),
      "exitCode": match job.exit_code {
        Some(code) => Json::number(code.to_double())
        None => Json::null()
      },
      "signal": Json::string(job.exit_signal),
    }),
  )
}

///|
pub async fn do_job_kill(service : Service, req : Json) -> Json raise {
  let job_id = json_string(req, "jobId")
  let job = match service.jobs.get(job_id) {
    Some(job) => job
    None => raise Failure("unknown job: \{job_id}")
  }
  if job.exit_code is None {
    job.proc.cancel()
    job.exit_signal = "SIGTERM"
  }
  ok_envelope(Json::object({ "killed": Json::boolean(true) }))
}
