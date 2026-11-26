// Session working directories, durable changes, and model context.
//
// Ported from deepseek-harness `packages/session/working-directory/src/index.ts`
// (225 lines): the `WorkingDirectoryService` at `:57-223`, the projection
// registration at `:82-89`, the required prompt context at `:90-96`, and the
// prepend assemble guard at `:97-110`.
//
// # Deviations from the TS source, all deliberate
//
// **Synchronous end to end** (chain theme 1). `ensure`/`set` are plain calls;
// the per-`Session` promise chain (`pending` at `:66`, `serialize` at
// `:208-222`) and the `operations` disposal drain (`:68`, `:111-114`) have no
// window to guard — synchronous calls cannot interleave — so both collapse
// into direct execution and the service keeps no pending table. The
// `lifecycle` AbortController that raced in-flight work likewise has nothing
// to abort; cancellation survives only as the caller-supplied `CancelSignal`,
// checked before the first filesystem call and after the last, which is the
// `signal_check` pattern `agent-loop` established.
//
// **The filesystem is a typed seam, not `ctx.fs`.** See `fs_seam.mbt`.
//
// **`ctx.systemPrompt`/`ctx.sessionProjections`/`ctx.agents` are constructor
// and install arguments.** The port's services are values the host threads
// explicitly (`SystemPrompt::register` documentation states why), so `install`
// takes the prompt handle and the agent registry, registers the context and
// the assemble guard through the service's own context, and files the
// projection with the registry the constructor received.
//
// **The assemble guard contains `ensure` failures instead of failing the
// assembly.** TS runs `await this.ensure(context.agent)` inside the
// `system-prompt/assemble` listener, and a throw rejects the whole assembly
// (`:99`). The ported waterfall listener cannot raise
// (`AssemblyWaterfall::on` — see its header), so a recovery failure is routed
// to the warning sink and the assembly proceeds with the recorded directory:
// the next explicit `ensure` or tool call surfaces the same failure.
//
// **The assemble context carries the agent by id.** TS hands the listener the
// live `Agent` (`context.agent`); the port's `AssembleContext` carries
// `agentId` as a field (`agent/dispatch.mbt` `assemble_context_for`), so the
// guard resolves the agent through the registry `install` received, and the
// context provider resolves the session through the session store. A context
// without an agent id, or one whose agent left the registry, is the `None`
// arm — TS's `context.agent === undefined`.
//
// **`agent.ctx.fiber.assertActive()` is a state check.** The port's `Context`
// exposes `state()`; `Disposed` is the port's "fiber inactive", and the same
// two call sites (`ensure` after stat, `commit` before append) check it and
// raise `WorkingDirectoryError::AgentInactive`.
//
// **Errors are one closed suberror.** Every TS `throw` on this path — a
// relative default directory, an empty `cd`, a missing directory, a failed
// notice queue, a backend filesystem failure — becomes one
// `WorkingDirectoryError` arm with the same message; the notice failure stays
// non-raising (warned through the host sink) because the committed state must
// survive it, exactly as `commit` at `:201-205` contains it.
//
// **The move event is `workspace-root/change`.** Upstream reserves it for Host
// moves of the directory and deprecates `working-directory/change`, which older
// releases wrote while their model could move the directory. The port reads
// only `workspace-root/change`: a stored `working-directory/change` moves
// nothing, so a Session with one resumes in its original project (or its
// deployment default) while its history still names the stored directory. The
// projection's state version is 3, matching upstream, so a row written at the
// earlier version is version-mismatched and the registry refolds the journal
// from `init` instead of trusting it.
//
// **The `working-directory/access` waterfall is not ported.** Upstream wraps
// `ensure`/`set` in a waterfall a resource operation (a checkout being removed)
// can hold, rejecting with the directory unchanged. The port's filesystem and
// its moves are host-owned and synchronous, so the host coordinates its own
// resource operations; there is no service-owned resource list to guard.
//
// **`AgentInactive` is the disposed-service failure.** Upstream aborts its
// lifecycle with `WORKING_DIRECTORY_UNAVAILABLE` when the service disposes; the
// port's synchronous service has no in-flight operations to abort, so the same
// failure surfaces at the next `ensure`/`set` through the owning context's
// disposed state and carries the same code.

///|
/// The durable event type a Host directory move appends.
/// Source: `index.ts` the `SessionEventMap` augmentation, `workspace-root/change`.
pub let change_event : String = "workspace-root/change"

///|
/// The deprecated move event earlier releases wrote.
/// Source: `index.ts` the `@deprecated` `working-directory/change` member.
/// No writer records it and readers ignore it, so a Session that holds one
/// resumes in its original project or its last Host move.
pub let legacy_change_event : String = "working-directory/change"

///|
/// The projection key holding one session's recorded directory.
/// Source: `index.ts:82` `register({ key: 'workingDirectory' })`.
pub let projection_key : String = "workingDirectory"

///|
/// The required prompt context naming the current directory.
/// Source: `index.ts:91` `context({ name: 'working-directory:current' })`.
pub let context_name : String = "working-directory:current"

///|
/// The service name the registry registers itself under.
/// Source: `index.ts:73` `super(ctx, 'workingDirectory')`.
pub let working_directory_service : String = "workingDirectory"

///|
/// Every failure the working-directory service raises.
/// Source: the failures of `index.ts` — the constructor's absolute-default
/// check, `set`'s empty path, `directory`'s not-found branch, recovery's
/// unavailable-both branch, and the disposed lifecycle — plus the port's own
/// seam, cancellation, and activity checks.
pub(all) suberror WorkingDirectoryError {
  /// The configured default directory is not absolute.
  /// Source: `:75` `defaultDirectory must be absolute`.
  DefaultNotAbsolute(String)
  /// `set` received an empty path.
  /// Source: `set`'s `WORKING_DIRECTORY_INVALID` branch.
  EmptyPath
  /// The requested or recovered path is not an existing directory.
  /// Source: `directory`'s `WORKING_DIRECTORY_NOT_FOUND` branch.
  DirectoryMissing(String)
  /// Neither the recorded directory nor the original project exists.
  /// Source: recovery's `WORKING_DIRECTORY_UNAVAILABLE` branch; the two paths
  /// are the original project and the recorded current directory.
  Unavailable(String, String)
  /// The backing filesystem failed. The port's typed seam result, standing in
  /// for a rejected backend promise.
  Fs(FsError)
  /// The caller's signal aborted the operation before a durable change.
  Canceled
  /// The owning context disposed between the checks. The port's form of a
  /// raised `agent.ctx.fiber.assertActive()`.
  AgentInactive
  /// The projection store rejected a read or registration.
  Projection(String)
  /// The session log rejected the change event.
  Session(String)
}

///|
/// Every `WorkingDirectoryError` code.
/// Source: `error.ts` `WORKING_DIRECTORY_ERROR_CODES`.
pub let working_directory_error_codes : Array[String] = [
  "WORKING_DIRECTORY_INVALID", "WORKING_DIRECTORY_NOT_FOUND", "WORKING_DIRECTORY_UNAVAILABLE",
]

///|
/// The stable code one failure routes on, or `None` when upstream raises
/// outside this taxonomy (a backend `FsError`, the caller's abort reason, a
/// log or projection failure).
/// Source: `error.ts` `WorkingDirectoryErrorCode`.
pub fn WorkingDirectoryError::code(self : WorkingDirectoryError) -> String? {
  match self {
    DefaultNotAbsolute(_) | EmptyPath => Some("WORKING_DIRECTORY_INVALID")
    DirectoryMissing(_) => Some("WORKING_DIRECTORY_NOT_FOUND")
    Unavailable(_, _) | AgentInactive => Some("WORKING_DIRECTORY_UNAVAILABLE")
    Fs(_) | Canceled | Projection(_) | Session(_) => None
  }
}

///|
/// The message of one working-directory failure.
pub fn WorkingDirectoryError::message(self : WorkingDirectoryError) -> String {
  match self {
    DefaultNotAbsolute(directory) =>
      "working-directory: defaultDirectory must be absolute: " +
      json_quote(directory)
    EmptyPath => "working-directory: path must not be empty"
    DirectoryMissing(path) =>
      "working-directory: directory does not exist: " + json_quote(path)
    Unavailable(original, current) =>
      "working-directory: directory does not exist: " +
      json_quote(original) +
      "; the current working directory " +
      json_quote(current) +
      " is also unavailable"
    Fs(error) => "working-directory: filesystem failure: " + error.message
    Canceled => "working-directory: canceled before the durable change"
    AgentInactive => "working-directory: the owning agent's context disposed"
    Projection(reason) => reason
    Session(reason) => reason
  }
}

///|
pub impl Show for WorkingDirectoryError with fn output(self, logger) {
  logger.write_string(self.message())
}

///|
/// Deployment default for Sessions without an original project directory.
/// Source: `index.ts:51-54` `Config`, as one plain struct the host fills.
pub(all) struct WorkingDirectoryConfig {
  /// Absolute execution-world fallback directory.
  default_directory : String
}

///|
/// One owner for each Session's effective directory and its model-visible
/// changes.
/// Source: `index.ts:57` `WorkingDirectoryService`.
pub struct WorkingDirectoryService[V] {
  priv service : @cordis.Service[V]
  /// The context that registered this service; prompt contributions file
  /// through it so a scoped owner's disposal removes them.
  priv accessor : @cordis.Context[V]
  priv projections : @session_projection.SessionProjectionRegistry[V]
  priv sessions : @session.SessionStore
  priv fs : WorkingDirectoryFs
  /// Absolute deployment fallback for Sessions with no recorded directory.
  default_directory : String
  /// Notice id counter, standing in for the id `createUserMessage` minted.
  priv notice_counter : Ref[Int]
  /// Where contained notice failures land; the default drops them.
  priv warning_sink : Ref[(String) -> Unit]
}

///|
/// JSON-quote one path the way the TS notices embedded it.
/// Source: the `JSON.stringify(previous)` sites at `:196-197`.
fn json_quote(value : String) -> String {
  let escaped = value
    .replace(old="\\", new="\\\\")
    .replace(old="\"", new="\\\"")
  "\"" + escaped + "\""
}

///|
/// Validate one directory state: a non-empty absolute path or null.
/// Source: `:81` `zod.string().min(1).refine(isAbsolute).nullable()`.
fn directory_state_schema(state : Json) -> Result[Unit, String] {
  match state {
    Null => Ok(())
    String(path) =>
      if path.length() > 0 && @util.is_absolute_path(path) {
        Ok(())
      } else {
        Err(
          "working directory state must be an absolute path or null, got " +
          json_quote(path),
        )
      }
    _ => Err("working directory state must be an absolute path or null")
  }
}

///|
/// Read the `cwd` field off one change-event payload.
fn payload_cwd(data : Json) -> String? {
  match data {
    Object(entries) =>
      match entries.get("cwd") {
        Some(String(path)) => Some(path)
        _ => None
      }
    _ => None
  }
}

///|
/// Create one working-directory service. The default directory must be
/// absolute; `install` performs the registrations.
/// Source: `index.ts:72-77` the constructor.
pub fn[V] WorkingDirectoryService::new(
  ctx : @cordis.Context[V],
  projections~ : @session_projection.SessionProjectionRegistry[V],
  sessions~ : @session.SessionStore,
  fs~ : WorkingDirectoryFs,
  config~ : WorkingDirectoryConfig,
) -> Result[WorkingDirectoryService[V], String] {
  if !@util.is_absolute_path(config.default_directory) {
    return Err(
      WorkingDirectoryError::DefaultNotAbsolute(config.default_directory).message(),
    )
  }
  Ok({
    service: @cordis.Service::new(ctx, working_directory_service),
    accessor: ctx,
    projections,
    sessions,
    fs,
    default_directory: config.default_directory,
    notice_counter: { val: 0, },
    warning_sink: { val: fn(_message) { () }, },
  })
}

///|
/// Route contained notice and guard failures to one sink. Registration and
/// projection failures still raise; the notice path is contained because the
/// committed state must survive it.
/// Source: `:204` `this.ctx.logger.warn`.
pub fn[V] WorkingDirectoryService::set_warning_sink(
  self : WorkingDirectoryService[V],
  sink : (String) -> Unit,
) -> Unit {
  self.warning_sink.val = sink
}

///|
/// Register the projection, the required prompt context, and the prepend
/// assemble guard. `prompt` is the system-prompt service and `agents` the
/// registry the guard resolves the assembling agent through. Returns the
/// composite disposer.
/// Source: `index.ts:79-115` `[Service.init]`.
pub fn[V] WorkingDirectoryService::install(
  self : WorkingDirectoryService[V],
  prompt : @system_prompt.SystemPrompt[V],
  agents~ : @agent.AgentRegistry[V],
) -> Result[() -> Unit, String] {
  let dispose_projection = self.projections.register(
    @session_projection.ProjectionDefinition::new(
      projection_key,
      directory_state_schema,
      fn(header, _inherited) {
        match header.cwd {
          Some(cwd) => Json::string(cwd)
          None => Json::null()
        }
      },
      fn(state, event) {
        match event.data {
          Extension(name, data) if name == change_event =>
            match payload_cwd(data) {
              Some(cwd) => Json::string(cwd)
              None => state
            }
          _ => state
        }
      },
      wire=@session_projection.ProjectionWire::new(directory_state_schema, fn(
        state,
      ) {
        state
      }),
      // Version 3 is upstream's: rows written at 1/2 fold a deprecated event
      // and are refolded from the journal instead of trusted.
      state_version=3,
    ),
  ) catch {
    error => return Err(error.message())
  }
  // The prompt contributions register through the service's own context:
  // a scoped owner's disposal removes them with the scope.
  let prompt_here = prompt.at(self.accessor)
  let dispose_context = match
    prompt_here.context(
      @system_prompt.PromptContext::new(
        context_name,
        match prompt.get_context_order("WORKING_DIRECTORY") {
          Some(order) => order
          None => 100.0
        },
        @system_prompt.Dynamic(fn(context) { self.context_text_of(context) }),
        interpolate=false,
        required=true,
      ),
    ) {
    Ok(dispose) => dispose
    Err(error) => {
      dispose_projection.dispose()
      return Err(error)
    }
  }
  // The prepend assemble guard: recover the directory before the rest of the
  // waterfall, then force the required context's text back in. Source:
  // `:97-110`.
  let dispose_guard = prompt_here.on_assemble(
    self.accessor,
    fn(_assembly, context, next) {
      match context.string_field(@agent.agent_id_field) {
        None => next()
        Some(agent_id) =>
          match agents.get(@session.session_id(agent_id)) {
            None => next()
            Some(agent) => {
              // Contained recovery: see the header's deviation note for why
              // a failure warns instead of rejecting the assembly.
              let outcome : Result[String, WorkingDirectoryError] = Ok(
                self.ensure(agent),
              ) catch {
                error => Err(error)
              }
              match outcome {
                Ok(_) => ()
                Err(error) =>
                  (self.warning_sink.val)(
                    "working-directory: assembly-time recovery failed: " +
                    error.message(),
                  )
              }
              let assembly = next()
              let text = self.context_text(agent.session)
              // Rebuild the context list with the required context's text
              // forced back in — the accepted entries are immutable values.
              let contexts : Array[@system_prompt.AssembledContext] = []
              let mut replaced = false
              for entry in assembly.contexts {
                if !replaced && entry.name == context_name {
                  contexts.push(@system_prompt.AssembledContext::{
                    name: context_name,
                    text,
                    interpolate: Some(false),
                  })
                  replaced = true
                } else {
                  contexts.push(entry)
                }
              }
              if !replaced {
                contexts.insert(0, @system_prompt.AssembledContext::{
                  name: context_name,
                  text,
                  interpolate: Some(false),
                })
              }
              { ..assembly, contexts, }
            }
          }
      }
    },
    prepend=true,
  )
  Ok(fn() {
    let _ = dispose_guard()
    let _ = dispose_context()
    dispose_projection.dispose()
    ()
  })
}

///|
/// Store this handle as this context's `workingDirectory` service.
/// Source: `index.ts:73` `super(ctx, 'workingDirectory')`.
pub fn[V] WorkingDirectoryService::register(
  self : WorkingDirectoryService[V],
  wrap : (WorkingDirectoryService[V]) -> V,
) -> Result[() -> Unit, @cordis.RegistryError] {
  self.service.register(wrap(self))
}

///|
/// Resolve the handle this context holds under `working_directory_service`.
/// Source: the proxy read `ctx.workingDirectory`.
pub fn[V] WorkingDirectoryService::from_context(
  ctx : @cordis.Context[V],
  unwrap : (V) -> WorkingDirectoryService[V]?,
) -> WorkingDirectoryService[V]? {
  match ctx.get(working_directory_service) {
    Some(value) =>
      match unwrap(value) {
        Some(service) => Some(service)
        None => None
      }
    None => None
  }
}

///|
/// Read the committed directory without filesystem I/O.
/// Source: `index.ts:122-125` `get`.
pub fn[V] WorkingDirectoryService::get(
  self : WorkingDirectoryService[V],
  session : @session.Session,
) -> String {
  match self.recorded_of(session) {
    Some(Json::String(recorded)) =>
      if recorded.length() > 0 {
        recorded
      } else {
        self.default_directory
      }
    _ => self.default_directory
  }
}

///|
/// The recorded directory state without the default applied. A read failure
/// answers `None`, the same "no recorded directory" the TS `stateOf` could
/// only produce by absence.
fn[V] WorkingDirectoryService::recorded_of(
  self : WorkingDirectoryService[V],
  session : @session.Session,
) -> Json? {
  self.projections.state_of(session, projection_key) catch {
    _error => None
  }
}

///|
/// Validate the current directory and restore the original project when it
/// disappeared.
/// Source: `index.ts:134-152` `ensure`.
pub fn[V] WorkingDirectoryService::ensure(
  self : WorkingDirectoryService[V],
  agent : @agent.Agent[V],
  signal? : @agent.CancelSignal,
) -> String raise WorkingDirectoryError {
  self.check_active(signal, agent)
  let current = self.get(agent.session)
  let target = match (self.fs.resolve)(current, None) {
    Ok(target) => target
    Err(reason) => raise WorkingDirectoryError::Fs(reason)
  }
  let info = match (self.fs.stat)(target) {
    Ok(info) => info
    Err(reason) => raise WorkingDirectoryError::Fs(reason)
  }
  self.check_active(signal, agent)
  match info {
    Some({ entry_type: Directory, }) => {
      // The recorded state can be null with a usable directory — the
      // projection has not seen a change event yet. Record one so the wire
      // view stops reporting null. Source: `:142-145`.
      match self.recorded_of(agent.session) {
        Some(Json::String(_)) => ()
        _ => self.append_change(agent.session, current)
      }
      current
    }
    _ => {
      let original = match agent.session.header.cwd {
        Some(cwd) => cwd
        None => self.default_directory
      }
      let restored = self.directory(original, original, missing=fn() {
        WorkingDirectoryError::Unavailable(original, current)
      })
      self.commit(agent, restored, true, signal)
      restored
    }
  }
}

///|
/// Move one Session's directory to `path`. Existing processes keep their
/// directories; callers are Host operations that chose the directory.
/// Source: `index.ts` `set`.
pub fn[V] WorkingDirectoryService::set(
  self : WorkingDirectoryService[V],
  agent : @agent.Agent[V],
  path : String,
  signal? : @agent.CancelSignal,
) -> String raise WorkingDirectoryError {
  if path.length() == 0 {
    raise WorkingDirectoryError::EmptyPath
  }
  self.check_active(signal, agent)
  let directory = self.directory(path, self.get(agent.session))
  self.commit(agent, directory, false, signal)
  directory
}

///|
/// The model-visible statement of the current directory.
/// Source: `index.ts:172-174` `contextText`.
fn[V] WorkingDirectoryService::context_text(
  self : WorkingDirectoryService[V],
  session : @session.Session,
) -> String {
  "Current working directory: " + json_quote(self.get(session)) + "."
}

///|
/// The context provider's form: resolve the session from the assemble
/// context's agent id, or answer "" without one.
/// Source: `:95` `context => context.agent === undefined ? '' : ...`.
fn[V] WorkingDirectoryService::context_text_of(
  self : WorkingDirectoryService[V],
  context : @system_prompt.AssembleContext,
) -> String {
  match context.string_field(@agent.agent_id_field) {
    Some(agent_id) =>
      match self.sessions.get(@session.session_id(agent_id)) {
        Some(session) => self.context_text(session)
        None => ""
      }
    None => ""
  }
}

///|
/// Resolve, stat, and canonicalize one directory, or fail.
/// Source: `index.ts` `directory`; `missing` lets recovery answer
/// `WORKING_DIRECTORY_UNAVAILABLE` instead of `WORKING_DIRECTORY_NOT_FOUND`.
fn[V] WorkingDirectoryService::directory(
  self : WorkingDirectoryService[V],
  path : String,
  cwd : String,
  missing? : () -> WorkingDirectoryError = fn() {
    WorkingDirectoryError::DirectoryMissing(path)
  },
) -> String raise WorkingDirectoryError {
  let target = match (self.fs.resolve)(path, Some(cwd)) {
    Ok(target) => target
    Err(reason) => raise WorkingDirectoryError::Fs(reason)
  }
  let info = match (self.fs.stat)(target) {
    Ok(info) => info
    Err(reason) => raise WorkingDirectoryError::Fs(reason)
  }
  match info {
    Some({ entry_type: Directory, }) =>
      match (self.fs.process_path)(target) {
        Ok(processed) => processed
        Err(reason) => raise WorkingDirectoryError::Fs(reason)
      }
    _ => raise missing()
  }
}

///|
/// Append one durable Host move.
/// Source: `commit`'s `session.append('workspace-root/change', { cwd })`.
fn[V] WorkingDirectoryService::append_change(
  self : WorkingDirectoryService[V],
  session : @session.Session,
  directory : String,
) -> Unit raise WorkingDirectoryError {
  let _ = self
  let _ = session.append(
    @session.Extension(
      change_event,
      Json::object({ "cwd": Json::string(directory) }),
    ),
  ) catch {
    error => raise WorkingDirectoryError::Session(error.message())
  }
}

///|
/// Commit one transition and queue its model-visible notice.
/// Source: `index.ts:186-206` `commit`.
fn[V] WorkingDirectoryService::commit(
  self : WorkingDirectoryService[V],
  agent : @agent.Agent[V],
  directory : String,
  recovered : Bool,
  signal : @agent.CancelSignal?,
) -> Unit raise WorkingDirectoryError {
  match signal {
    Some(signal) =>
      if signal.is_aborted() {
        raise WorkingDirectoryError::Canceled
      }
    None => ()
  }
  if agent.ctx().state() == @cordis.Disposed {
    raise WorkingDirectoryError::AgentInactive
  }
  let previous = self.get(agent.session)
  if previous == directory {
    return
  }
  self.append_change(agent.session, directory)
  self.notice_counter.val = self.notice_counter.val + 1
  let text = if recovered {
    "The working directory " +
    json_quote(previous) +
    " is unavailable. The working directory is now " +
    json_quote(directory) +
    "."
  } else {
    "The working directory changed from " +
    json_quote(previous) +
    " to " +
    json_quote(directory) +
    "."
  }
  let notice = @llm.create_user_message(
    id=@llm.message_id(
      "working-directory-notice-" + self.notice_counter.val.to_string(),
    ),
    content=[@llm.Text({ text, })],
    source=@llm.Named("working-directory", @llm.Undeclared),
  )
  // A notice failure is warned without reverting the committed state.
  // Source: `:201-205`.
  let _ = (agent.driver().inject)(notice) catch {
    error =>
      (self.warning_sink.val)(
        "working-directory: committed " +
        json_quote(directory) +
        ", but could not queue its notice: " +
        error.to_string(),
      )
  }
}

///|
/// The shared activity gate: signal first, then the owning context.
/// Source: `:140` `control.throwIfAborted(); agent.ctx.fiber.assertActive()`
/// and the same pair in `commit` at `:187-188`.
fn[V] WorkingDirectoryService::check_active(
  self : WorkingDirectoryService[V],
  signal : @agent.CancelSignal?,
  agent : @agent.Agent[V],
) -> Unit raise WorkingDirectoryError {
  let _ = self
  match signal {
    Some(signal) =>
      if signal.is_aborted() {
        raise WorkingDirectoryError::Canceled
      }
    None => ()
  }
  if agent.ctx().state() == @cordis.Disposed {
    raise WorkingDirectoryError::AgentInactive
  }
}
