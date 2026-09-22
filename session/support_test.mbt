// Shared builders for the session blackbox suites. Every helper panics on a
// rejected input so a test body reads as the construction it describes; the
// rejections themselves are asserted in `types_test.mbt`.
//
// `event` takes no surface marker by default, so it builds log-only records;
// the typed builders default to `Append`, which is what the specs' surface
// events carry. A markerless surface-eligible event is written out as a record
// literal where a test needs one.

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
    source=@llm.Plugin(plugin, @llm.Undeclared),
  )
}

///|
fn system_message(id : String, value : String, plugin : String) -> @llm.Message {
  @llm.create_system_message(id=@llm.message_id(id), text=value, plugin~)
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
      message: system_message("m\{at}", value, "test-plugin"),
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
