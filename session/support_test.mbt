// Shared builders for the session blackbox suites. Every helper panics on a
// rejected input so a test body reads as the construction it describes; the
// rejections themselves are asserted in `types_test.mbt`.
//
// `event` takes no surface marker by default, so it builds log-only records;
// the typed builders default to `Append`, which is what the specs' surface
// events carry. A markerless surface-eligible event is written out as a record
// literal where a test needs one.
//
// 0.2.1-rc.2 sync: system messages carry the first-class `SystemPrompt`
// source (the old plugin-attributed helper argument is gone), developer
// messages and tool schemas get their own builders, and tool results are
// tool-role messages whose content is their own (see `llm/message.mbt`).

///|
fn seq(value : Int) -> @session.SessionSeq {
  match @session.session_seq(value) {
    Ok(value) => value
    Err(message) => {
      println("unexpected SessionSeq rejection: \{message}")
      panic()
    }
  }
}

///|
fn offset(value : Int) -> @session.SessionLogOffset {
  match @session.session_log_offset(value) {
    Ok(value) => value
    Err(message) => {
      println("unexpected SessionLogOffset rejection: \{message}")
      panic()
    }
  }
}

///|
fn seqs(values : Array[Int]) -> Array[@session.SessionSeq] {
  values.map(seq)
}

///|
fn text(value : String) -> @llm.ContentBlock {
  @llm.Text({ text: value, })
}

///|
fn user_message(id : String, value : String) -> @llm.Message {
  @llm.create_user_message(
    id=@llm.message_id(id),
    content=[text(value)],
    source=@llm.MessageSource::User,
  )
}

///|
fn plugin_message(id : String, value : String, plugin : String) -> @llm.Message {
  @llm.create_user_message(
    id=@llm.message_id(id),
    content=[text(value)],
    source=@llm.Named(plugin, @llm.Undeclared),
  )
}

///|
fn system_message(id : String, value : String) -> @llm.Message {
  @llm.create_system_message(id=@llm.message_id(id), text=value)
}

///|
/// One developer message carrying explicit content blocks — tool additions
/// and removals ride these.
fn developer_message(
  id : String,
  blocks : Array[@llm.ContentBlock],
) -> @llm.Message {
  @llm.create_developer_message(
    id=@llm.message_id(id),
    content=blocks,
    source=@llm.Named("test", @llm.Undeclared),
  )
}

///|
/// The fixture call config every request/header fixture shares.
fn fixture_config() -> @llm.LlmCallConfig {
  {
    provider: "mock",
    model: "mock",
    reasoning_effort: None,
    temperature: None,
    max_tokens: None,
    stop: None,
  }
}

///|
fn assistant_message(id : String, value : String) -> @llm.Message {
  @llm.create_assistant_message(
    id=@llm.message_id(id),
    content=[text(value)],
    provider="mock",
    model="mock",
  )
}

///|
fn tool_result_message(
  id : String,
  call_id : String,
  value : String,
  is_error : Bool,
) -> @llm.Message {
  @llm.create_tool_result_message(id=@llm.message_id(id), input={
    call_id: @llm.tool_call_id(call_id),
    content: [text(value)],
    is_error,
  })
}

///|
fn sources(values : Array[Int]?) -> Array[@session.SessionSeq]? {
  match values {
    None => None
    Some(values) => Some(seqs(values))
  }
}

///|
/// The timestamp every fixture event carries unless a case supplies its own.
///
/// A realistic `Date.now()`: ~1.76e12, far beyond what MoonBit's 32-bit `Int`
/// can hold. It is the DEFAULT rather than a one-off, so the widened
/// `SessionEvent.time` is pinned by the whole suite instead of a single case —
/// the shape the gate found untested.
let fixture_time : Int64 = 1760000000000L

///|
fn event(
  at : Int,
  data : @session.SessionEventData,
  time? : Int64 = fixture_time,
  op? : @session.SurfaceOp,
  source_event_seqs? : Array[Int],
  ignorable? : Bool = false,
) -> @session.SessionEvent {
  {
    seq: seq(at),
    time,
    data,
    ignorable,
    surface_op: op,
    source_event_seqs: sources(source_event_seqs),
  }
}

///|
fn user_event(
  at : Int,
  op? : @session.SurfaceOp = @session.Append,
  source_event_seqs? : Array[Int],
) -> @session.SessionEvent {
  event(
    at,
    @session.UserMessage(user_message("m\{at}", "u\{at}")),
    op~,
    source_event_seqs?,
  )
}

///|
fn replacement_event(
  at : Int,
  value : String,
  op? : @session.SurfaceOp = @session.Append,
  source_event_seqs? : Array[Int],
) -> @session.SessionEvent {
  event(
    at,
    @session.UserMessage(plugin_message("m\{at}", value, "test")),
    op~,
    source_event_seqs?,
  )
}

///|
fn system_event(
  at : Int,
  value : String,
  op? : @session.SurfaceOp = @session.Append,
  source_event_seqs? : Array[Int],
) -> @session.SessionEvent {
  event(
    at,
    @session.SystemMessage({
      turn: 1,
      step: 1,
      message: system_message("m\{at}", value),
    }),
    op~,
    source_event_seqs?,
  )
}

///|
fn developer_event(
  at : Int,
  blocks : Array[@llm.ContentBlock],
  header_seq? : Int,
  turn? : Int = 1,
  step? : Int = 1,
  op? : @session.SurfaceOp = @session.Append,
  source_event_seqs? : Array[Int],
) -> @session.SessionEvent {
  let resolved_header_seq = match header_seq {
    None => None
    Some(value) => Some(seq(value))
  }
  event(
    at,
    @session.DeveloperMessage({
      turn,
      step,
      message: developer_message("m\{at}", blocks),
      header_seq: resolved_header_seq,
    }),
    op~,
    source_event_seqs?,
  )
}

///|
fn assistant_event(
  at : Int,
  value : String,
  op? : @session.SurfaceOp = @session.Append,
  source_event_seqs? : Array[Int],
) -> @session.SessionEvent {
  event(
    at,
    @session.AssistantMessage({
      turn: 1,
      step: 1,
      message: assistant_message("m\{at}", value),
      stream: [],
      usage: None,
      interrupted: false,
    }),
    op~,
    source_event_seqs?,
  )
}

///|
fn tool_result_event(
  at : Int,
  call_id : String,
  value : String,
  op? : @session.SurfaceOp = @session.Append,
  source_event_seqs? : Array[Int],
  is_error? : Bool = false,
  meta? : Json,
  id? : String,
) -> @session.SessionEvent {
  // A surface replacement must preserve the message identity, so a caller
  // comparing two results spells the id out rather than taking the default.
  let message_id = match id {
    None => "m\{at}"
    Some(id) => id
  }
  event(
    at,
    @session.ToolResult({
      turn: 1,
      step: 1,
      message: tool_result_message(message_id, call_id, value, is_error),
      error: None,
      meta,
    }),
    op~,
    source_event_seqs?,
  )
}

///|
fn turn_start_event(at : Int) -> @session.SessionEvent {
  event(at, @session.TurnStart({ turn: 1, }))
}

///|
fn turn_end_event(at : Int) -> @session.SessionEvent {
  event(at, @session.TurnEnd({ turn: 1, reason: @session.Completed, }))
}

///|
fn request_header_event(
  at : Int,
  header : @session.EpochHeader,
  reason : @session.RequestHeaderReason,
) -> @session.SessionEvent {
  event(at, @session.RequestHeader({ header, reason, starts_series: false, }))
}

///|
fn replace(start : Int, end : Int) -> @session.SurfaceOp {
  @session.Replace(seq(start), seq(end))
}

///|
/// The tool names of an assembled tool list — the comparable projection of a
/// `ToolSchema`, which carries a raw `Json` and so implements neither `Eq` nor
/// `Debug`.
fn tool_names(tools : Array[@llm.ToolSchema]?) -> Array[String]? {
  match tools {
    None => None
    Some(tools) => Some(tools.map(fn(schema) { schema.name }))
  }
}

///|
/// Unwrap a fold result, panicking with the rejection text on failure.
fn folded(
  events : Array[@session.SessionEvent],
  projections? : Array[&@session.SessionMessageProjection],
) -> @session.SurfaceFoldResult {
  match @session.fold_surface(events, projections?) {
    Ok(result) => result
    Err(error) => {
      println("unexpected fold rejection: \{error.message()}")
      panic()
    }
  }
}

///|
/// Unwrap the rejection text of a fold, panicking when the fold accepted.
fn fold_rejection(events : Array[@session.SessionEvent]) -> String {
  match @session.fold_surface(events) {
    Ok(_) => {
      println("expected the fold to reject these events")
      panic()
    }
    Err(error) => error.message()
  }
}

///|
/// Unwrap the rejection text of a projected fold, panicking when it accepted.
fn projected_rejection(
  events : Array[@session.SessionEvent],
  projections : Array[&@session.SessionMessageProjection],
) -> String {
  match @session.fold_surface(events, projections~) {
    Ok(_) => {
      println("expected the projected fold to reject these events")
      panic()
    }
    Err(error) => error.message()
  }
}

///|
/// One event's surface-metadata rejection text, panicking when it validates.
fn metadata_rejection(event : @session.SessionEvent) -> String {
  match @session.validate_surface_metadata(event) {
    Ok(_) => {
      println("expected the surface metadata to be rejected")
      panic()
    }
    Err(error) => error.message()
  }
}

///|
/// One event's data-validation rejection text, panicking when it validates.
fn data_rejection(event : @session.SessionEvent, subject : String) -> String {
  match @session.validate_session_event_data(event, subject) {
    Ok(_) => {
      println("expected the event data to be rejected")
      panic()
    }
    Err(error) => error.message()
  }
}

///|
/// The live surface of a manager, panicking on a rejected read.
fn manager_nodes(
  manager : @session.SurfaceManager,
) -> Array[@session.SessionSeq] {
  match manager.nodes() {
    Ok(nodes) => nodes
    Err(error) => {
      println("unexpected surface read rejection: \{error.message()}")
      panic()
    }
  }
}

///|
/// A manager's replace generation, panicking on a rejected read.
fn manager_replace_generation(manager : @session.SurfaceManager) -> Int {
  match manager.replace_generation() {
    Ok(generation) => generation
    Err(error) => {
      println("unexpected generation read rejection: \{error.message()}")
      panic()
    }
  }
}

///|
/// A manager's content generation, panicking on a rejected read.
fn manager_content_generation(manager : @session.SurfaceManager) -> Int {
  match manager.content_generation() {
    Ok(generation) => generation
    Err(error) => {
      println("unexpected generation read rejection: \{error.message()}")
      panic()
    }
  }
}

///|
/// One manager read's rejection text, panicking when the read succeeds.
fn manager_rejection(
  read : () -> Result[Unit, @session.SessionSurfaceError],
) -> String {
  match read() {
    Ok(_) => {
      println("expected the surface read to reject")
      panic()
    }
    Err(error) => error.message()
  }
}

///|
/// Project a fold's live nodes into the messages they derive to.
fn fold_messages(
  events : Array[@session.SessionEvent],
  result : @session.SurfaceFoldResult,
) -> Array[@llm.Message] {
  let messages : Array[@llm.Message] = []
  for node in result.nodes {
    match
      @session.derive_event_message(
        events[node.value],
        projected_messages=result.projected_messages,
      ) {
      Some(message) => messages.push(message)
      None => ()
    }
  }
  messages
}

///|
/// Project a manager's live nodes into the messages they derive to.
fn manager_messages(
  manager : @session.SurfaceManager,
  events : Array[@session.SessionEvent],
) -> Array[@llm.Message] {
  let messages : Array[@llm.Message] = []
  for node in manager_nodes(manager) {
    match manager.derive_event_message(events[node.value]) {
      Ok(Some(message)) => messages.push(message)
      Ok(None) => ()
      Err(error) => {
        println("unexpected projection rejection: \{error.message()}")
        panic()
      }
    }
  }
  messages
}

// ---------------------------------------------------------------------------
// Stage 3 fixtures: the store, session, and repair suites below share these.
// ---------------------------------------------------------------------------

///|
/// The clock every store- and session-level fixture reads, so a synthesized
/// header, an appended event, and a derived cache are all reproducible.
fn test_clock() -> @session.SessionClock {
  fn() { fixture_time }
}

///|
/// A store whose minted ids and sessions read the fixed test clock.
fn test_store() -> @session.SessionStore {
  @session.SessionStore::new(clock=test_clock())
}

///|
/// The rejection message of one store/session operation, or `"accepted"` when
/// it did not reject.
fn rejection(run : () -> Unit raise @session.SessionError) -> String {
  try {
    run()
    "accepted"
  } catch {
    error => error.message()
  }
}

///|
/// The rejection message and fork code of one fork call.
fn fork_rejection(
  run : () -> Unit raise @session.SessionError,
) -> (String, String) {
  try {
    run()
    ("accepted", "accepted")
  } catch {
    error =>
      match error.fork_code() {
        Some(code) => (error.message(), code.code())
        None => (error.message(), "no fork code")
      }
  }
}

///|
/// A turn/start event for one exact turn, seq, and timestamp.
fn turn_start_at(at : Int, turn : Int, time : Int64) -> @session.SessionEvent {
  event(at, @session.TurnStart({ turn, }), time~)
}

///|
/// A completed turn/end event for one exact turn, seq, and timestamp.
fn turn_end_at(at : Int, turn : Int, time : Int64) -> @session.SessionEvent {
  event(at, @session.TurnEnd({ turn, reason: @session.Completed, }), time~)
}

///|
/// A step/start event for one exact turn/step, seq, and timestamp.
fn step_start_at(
  at : Int,
  turn : Int,
  step : Int,
  time : Int64,
) -> @session.SessionEvent {
  event(at, @session.StepStart({ turn, step, }), time~)
}

///|
/// A step/end event for one exact turn/step, seq, and timestamp.
fn step_end_at(
  at : Int,
  turn : Int,
  step : Int,
  time : Int64,
) -> @session.SessionEvent {
  event(at, @session.StepEnd({ turn, step, }), time~)
}

///|
/// An assistant/message event carrying explicit content blocks — the shape a
/// tool-calling step produces.
fn assistant_blocks_event(
  at : Int,
  turn : Int,
  step : Int,
  blocks : Array[@llm.ContentBlock],
  time : Int64,
) -> @session.SessionEvent {
  event(
    at,
    @session.AssistantMessage({
      turn,
      step,
      message: @llm.create_assistant_message(
        id=@llm.message_id("m\{at}"),
        content=blocks,
        provider="mock",
        model="mock",
      ),
      stream: [],
      usage: None,
      interrupted: false,
    }),
    time~,
  )
}

///|
/// A `tool/call` event recording one assistant tool call as started.
fn tool_call_at(
  at : Int,
  turn : Int,
  step : Int,
  call_id : String,
  time : Int64,
) -> @session.SessionEvent {
  event(
    at,
    @session.ToolCall({
      turn,
      step,
      call_id: @llm.tool_call_id(call_id),
      name: "bash",
      arguments: "{}",
    }),
    time~,
  )
}

///|
/// A `tool/result` event with empty content, the settlement the repair spec
/// uses for a call that completed.
fn tool_result_at(
  at : Int,
  turn : Int,
  step : Int,
  call_id : String,
  time : Int64,
) -> @session.SessionEvent {
  event(
    at,
    @session.ToolResult({
      turn,
      step,
      message: @llm.create_tool_result_message(id=@llm.message_id("m\{at}"), input={
        call_id: @llm.tool_call_id(call_id),
        content: [],
        is_error: false,
      }),
      error: None,
      meta: None,
    }),
    time~,
    op=@session.Append,
  )
}

///|
/// A detached session reading the fixed test clock.
fn detached_session(
  id : String,
) -> @session.Session raise @session.SessionError {
  @session.Session::create(@session.session_id(id), clock=test_clock())
}

///|
/// A detached session seeded with the given events.
fn seeded_session(
  id : String,
  seed : Array[@session.SessionEvent],
) -> @session.Session raise @session.SessionError {
  @session.Session::create(@session.session_id(id), seed~, clock=test_clock())
}

///|
/// Append one payload to a session, forwarding optional surface metadata.
fn appended(
  session : @session.Session,
  data : @session.SessionEventData,
  surface_op? : @session.SurfaceOp,
  source_event_seqs? : Array[@session.SessionSeq],
) -> @session.SessionEvent raise @session.SessionError {
  session.append(data, surface_op?, source_event_seqs?)
}

///|
/// Append one user message at the surface, the shape most cases need.
fn append_user(
  session : @session.Session,
  id : String,
  value : String,
) -> @session.SessionEvent raise @session.SessionError {
  session.append(
    @session.UserMessage(user_message(id, value)),
    surface_op=@session.Append,
  )
}

///|
/// A user message with the given id, text, and source, for the
/// injected-context cases.
fn user_message_from(
  id : String,
  value : String,
  source : @llm.MessageSource,
) -> @llm.Message {
  @llm.create_user_message(
    id=@llm.message_id(id),
    content=[text(value)],
    source~,
  )
}

///|
/// The roles of a derived history, the comparable projection the spec's
/// `messages.map(m => m.role)` produces.
fn roles(messages : Array[@llm.Message]) -> Array[@llm.Role] {
  messages.map(fn(message) { message.role })
}

///|
/// The first `count` elements of an array, for the "seed prefix" assertions
/// the spec writes as `snapshotEvents().slice(0, n)`.
fn[T] take(values : Array[T], count : Int) -> Array[T] {
  let taken : Array[T] = []
  let mut index = 0
  while index < count && index < values.length() {
    taken.push(values[index])
    index = index + 1
  }
  taken
}

///|
/// Append one closed turn: turn/start, one surface user message, turn/end.
/// Source: `fork.spec.ts:21` `appendClosedTurn`.
fn append_closed_turn(
  session : @session.Session,
  turn : Int,
  value : String,
  reason? : @session.TurnEndReason = @session.Completed,
) -> Unit raise @session.SessionError {
  let _ = appended(session, @session.TurnStart({ turn, }))
  let _ = appended(
    session,
    @session.UserMessage(user_message("m\{turn}", value)),
    surface_op=@session.Append,
  )
  let _ = appended(session, @session.TurnEnd({ turn, reason, }))
}

///|
/// Append a turn that never ends. Source: `fork.spec.ts:35` `appendOpenTurn`.
fn append_open_turn(
  session : @session.Session,
  turn : Int,
) -> Unit raise @session.SessionError {
  let _ = appended(session, @session.TurnStart({ turn, }))
  let _ = appended(
    session,
    @session.UserMessage(user_message("m\{turn}", "open \{turn}")),
    surface_op=@session.Append,
  )
}

///|
/// The seq of a session's last event. Source: `fork.spec.ts:49` `lastSeq`.
fn last_seq(session : @session.Session) -> @session.SessionSeq {
  session.snapshot_events()[session.seq().value - 1].seq
}

///|
/// A seeded child's fork-inherited prefix. Source: `fork.spec.ts:56`
/// `inherited`.
fn inherited(session : @session.Session) -> Array[@session.SessionEvent] {
  session.snapshot_events(to=session.inherited_event_count)
}

///|
/// Create a live session with creation metadata, the shape `fork.spec.ts`
/// uses at its call sites.
fn create_session(
  store : @session.SessionStore,
  id : String,
  cwd? : String,
  parent? : String,
  origin? : @session.SessionOrigin,
  delegation_depth? : Int,
  is_seeded? : Bool,
) -> @session.Session raise @session.SessionError {
  let meta : @session.SessionMetaOptions = {
    cwd,
    parent_session: match parent {
      Some(parent) => Some(@session.session_id(parent))
      None => None
    },
    created_at: None,
    is_seeded,
    origin,
    delegation_depth,
    agent_preset: None,
  }
  @session.SessionStore::create(
    store,
    id=@session.session_id(id),
    options=@session.Created({
      seed: None,
      inherited_event_count: None,
      meta: Some(meta),
    }),
  )
}
