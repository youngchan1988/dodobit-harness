// Mandatory native v4 relationships; incomplete tails retain their open
// transactions.
//
// Ported from deepseek-harness
// `packages/session/session-format-v3-to-v4/src/relationships.ts` (385 lines).
//
// Deviations from the TS source, all deliberate:
// - The TS `Relationships` class is `V4Relationships`, a record with mutable
//   fields. There is no constructor side effect: `V4Relationships::new`
//   performs the orphan-compaction scan the TS constructor performs, and
//   `accept` mutates the record in place. No state survives between reads.
// - `isDeepStrictEqual` is `Json` equality. A `Json` object compares its
//   members independently of insertion order, which is the property the TS
//   comparison relies on for PTC dispatch payloads.
// - `Array.prototype.splice` is rebuilt explicitly; the resulting surface is
//   the same ordered array.
// - `findLast` is a reverse scan, and `readonly` sets of names are ordered
//   `Array[String]`s with `contains`, matching `known_event_types.mbt`.
// - Rejection texts are the TS texts, so a caller migrating an expectation
//   from the TS suite keeps the diagnostic.

///|
/// Event types that own a surface node.
/// Source: `relationships.ts:6` `SURFACE_TYPES`.
let v4_surface_type_names : Array[String] = [
  "system/message", "user/message", "developer/message", "assistant/message", "tool/result",
]

///|
/// Event types admitted at the turn/step coordinates they name.
/// Source: `relationships.ts:7` `STEP_EVENT_TYPES`.
let v4_step_event_type_names : Array[String] = [
  "system/message", "developer/message", "assistant/attempt",
]

///|
/// Event types this engine interprets.
/// Source: `relationships.ts:8` `RELATIONSHIP_TYPES`.
let v4_relationship_type_names : Array[String] = [
  "system/message", "user/message", "developer/message", "assistant/message", "tool/result",
  "assistant/attempt", "turn/start", "turn/end", "step/start", "step/end", "tool/call",
  "request/header", "request/context", "tool/ptc-dispatch-start", "tool/ptc-dispatch",
  "llm/retry", "llm/retry-started", "session/title", "session/title-llm-request",
  "command/run", "command/done", "compaction/start", "compaction/summary", "compaction/end",
  "compaction/prune", "session/end-seed",
]

///|
/// One advertised tool call's lifecycle state.
/// Source: `relationships.ts:42` `ToolState`.
priv struct V4ToolState {
  name : Json
  arguments : Json
  mut started : Bool
}

///|
/// One open compaction transaction.
/// Source: `relationships.ts:48` `Compaction`.
priv struct V4Compaction {
  id : String
  command : Json
  turn : Int?
  seq : Int
  mut summarized : Bool
}

///|
/// One PTC dispatch transaction.
/// Source: `relationships.ts:59` `dispatches`.
priv struct V4Dispatch {
  data : Map[String, Json]
  mut settled : Bool
}

///|
/// One native artifact's lifecycle state; no state survives between reads.
/// Source: `relationships.ts:57` `class Relationships`.
priv struct V4Relationships {
  events : Array[SessionFormatEvent]
  known_event_types : Array[String]
  mut turn : Int?
  mut step : Int?
  mut next_turn : Int
  mut next_step : Int
  mut provider : Json
  mut surface : Array[Int]
  mut protected_head : Int?
  mut compaction : V4Compaction?
  mut tools : Map[String, V4ToolState]
  dispatches : Map[String, V4Dispatch]
  retries : Array[Map[String, Json]]
  started_retries : Array[String]
  commands : Array[String]
  orphan_compactions : Array[Int]
}

///|
/// Build one artifact's relationship state, recording the compactions an
/// inherited boundary orphans.
/// Source: `relationships.ts:69` the constructor.
fn V4Relationships::new(
  artifact : SessionFormatArtifact,
  known_event_types : Array[String],
) -> V4Relationships {
  let orphan_compactions : Array[Int] = []
  let mut start : Int? = None
  for event in artifact.events {
    if !known_event_types.contains(event.type_) {
      continue
    }
    if event.type_ == "compaction/start" {
      start = Some(event.seq)
    }
    if event.type_ == "compaction/end" {
      start = None
    }
    if event.type_ == "session/end-seed" {
      match start {
        Some(seq) => orphan_compactions.push(seq)
        None => ()
      }
      start = None
    }
  }
  {
    events: artifact.events,
    known_event_types,
    turn: None,
    step: None,
    next_turn: 1,
    next_step: 1,
    provider: Json::null(),
    surface: [],
    protected_head: None,
    compaction: None,
    tools: Map([]),
    dispatches: Map([]),
    retries: [],
    started_retries: [],
    commands: [],
    orphan_compactions,
  }
}

///|
/// The first array position holding `value`, or `-1`.
fn index_of_int(values : Array[Int], value : Int) -> Int {
  let mut index = 0
  while index < values.length() {
    if values[index] == value {
      return index
    }
    index = index + 1
  }
  -1
}

///|
/// The double value of one JSON number field, when it is a number.
fn number_field(data : Map[String, Json], key : String) -> Double? {
  json_number_or_none(data.get(key).unwrap_or(Json::null()))
}

///|
/// Whether a JSON value is exactly the number `expected`.
fn is_number(value : Json, expected : Int) -> Bool {
  match value {
    Number(number, ..) => number == expected.to_double()
    _ => false
  }
}

///|
/// The string payload of one JSON value, or the empty string.
fn string_or_empty(value : Json) -> String {
  match value {
    String(text) => text
    _ => ""
  }
}

///|
/// Read one nullable turn coordinate: JSON `null` is `None`, a number is a
/// validated count, and anything else is refused.
fn nullable_turn(
  value : Json,
  subject : String,
) -> Int? raise SessionFormatError {
  match value {
    Null => None
    _ => Some(session_format_count(value, subject))
  }
}

///|
/// Require the open turn before an operation that belongs to one.
fn V4Relationships::require_turn(
  self : V4Relationships,
  type_name : String,
) -> Unit raise SessionFormatError {
  if self.turn is None {
    raise Invalid(type_name + " is outside an open turn")
  }
}

///|
/// Require the event to name the open turn and step.
/// Source: `relationships.ts:100` `requireStep`.
fn V4Relationships::require_step(
  self : V4Relationships,
  event : SessionFormatEvent,
  data : Map[String, Json],
) -> Unit raise SessionFormatError {
  let turn_ok = match (self.turn, number_field(data, "turn")) {
    (Some(turn), Some(value)) => value == turn.to_double()
    _ => false
  }
  let step_ok = match (self.step, number_field(data, "step")) {
    (Some(step), Some(value)) => value == step.to_double()
    _ => false
  }
  if !turn_ok || !step_ok {
    raise Invalid(event.type_ + " does not match an open turn and step")
  }
}

///|
/// Require every advertised tool call to have settled.
/// Source: `relationships.ts:104` `closeTools`.
fn V4Relationships::close_tools(
  self : V4Relationships,
  type_name : String,
) -> Unit raise SessionFormatError {
  if self.tools.length() != 0 {
    let mut pending = ""
    let mut found = false
    for key, _ in self.tools {
      if !found {
        pending = key
        found = true
      }
    }
    raise Invalid(type_name + " leaves unresolved tool call " + pending)
  }
  self.tools = Map([])
}

///|
/// Validate one developer message's header reference and tool additions.
/// Source: `relationships.ts:111` `developer`.
fn V4Relationships::developer(
  self : V4Relationships,
  event : SessionFormatEvent,
  data : Map[String, Json],
) -> Unit raise SessionFormatError {
  let header_value = match data.get("headerSeq") {
    Some(value) => value
    None => return
  }
  let header_seq = v4_earlier(
    header_value,
    event.seq,
    "developer/message headerSeq",
  )
  let header_event = if header_seq < self.events.length() {
    Some(self.events[header_seq])
  } else {
    None
  }
  match header_event {
    Some(header_event) =>
      if header_event.type_ != "request/header" {
        raise Invalid(
          "developer/message headerSeq must reference an earlier request/header",
        )
      }
    None =>
      raise Invalid(
        "developer/message headerSeq must reference an earlier request/header",
      )
  }
  let header_event = self.events[header_seq]
  if !self.known_event_types.contains(header_event.type_) {
    raise Invalid(
      "developer/message headerSeq must reference a known request/header",
    )
  }
  let header_record = v4_record(header_event.data, "request/header data")
  let request_header = v4_record(
    header_record.get("header").unwrap_or(Json::null()),
    "request header",
  )
  let tools = request_header.get("tools").unwrap_or(Json::null())
  let message = v4_record(
    data.get("message").unwrap_or(Json::null()),
    "developer message",
  )
  let content = v4_array(
    message.get("content").unwrap_or(Json::null()),
    "developer content",
  )
  for value in content {
    let block = match json_object_or_none(value) {
      Some(block) => block
      None => continue
    }
    if !(block.get("type") is Some(String("tool-addition"))) {
      continue
    }
    let tool_name = string_or_empty(
      block.get("toolName").unwrap_or(Json::null()),
    )
    let definitions : Array[Map[String, Json]] = []
    match tools {
      Array(entries) =>
        for entry in entries {
          match json_object_or_none(entry) {
            Some(entry) =>
              if string_or_empty(entry.get("name").unwrap_or(Json::null())) ==
                tool_name {
                definitions.push(entry)
              }
            None => ()
          }
        }
      _ => ()
    }
    if definitions.length() != 1 {
      raise Invalid(
        "developer/message tool-addition \"" +
        tool_name +
        "\" must name exactly one tool in headerSeq " +
        header_seq.to_string(),
      )
    }
    let definition = definitions[0]
    let description_ok = definition.get("description") is Some(String(_))
    let parameters_ok = definition.get("parameters") is Some(Object(_))
    if !description_ok || !parameters_ok {
      raise Invalid(
        "developer/message tool-addition \"" +
        tool_name +
        "\" requires a complete tool definition in headerSeq " +
        header_seq.to_string(),
      )
    }
  }
}

///|
/// Fold one surface transition into the current surface.
/// Source: `relationships.ts:139` `foldSurface`.
fn V4Relationships::fold_surface(
  self : V4Relationships,
  event : SessionFormatEvent,
) -> Unit raise SessionFormatError {
  if !v4_surface_type_names.contains(event.type_) {
    return
  }
  if event.type_ == "system/message" &&
    self.surface.length() > 0 &&
    self.protected_head is None {
    raise Invalid("system/message requires a protected first surface head")
  }
  match event.surface_op {
    Some(Append) => {
      if event.type_ == "system/message" && self.surface.length() == 0 {
        self.protected_head = Some(event.seq)
      }
      self.surface.push(event.seq)
    }
    Some(Replace(start_seq~, end_seq~)) => {
      let replacement_start = v4_earlier(
        Json::number(start_seq.to_double()),
        event.seq,
        "replacement start",
      )
      let replacement_end = v4_earlier(
        Json::number(end_seq.to_double()),
        event.seq,
        "replacement end",
      )
      let first = index_of_int(self.surface, replacement_start)
      let last = index_of_int(self.surface, replacement_end)
      if first < 0 || last < first {
        raise Invalid(
          event.type_ + " replacement range is not on the current surface",
        )
      }
      let removed : Array[Int] = []
      let mut index = first
      while index <= last {
        removed.push(self.surface[index])
        index = index + 1
      }
      let sources = match event.source_event_seqs {
        Some(sources) => sources
        None => raise Invalid("replacement sourceEventSeqs requires an array")
      }
      for removed_seq in removed {
        if !sources.contains(removed_seq) {
          raise Invalid(
            "replacement sourceEventSeqs omit a shadowed surface node",
          )
        }
      }
      match self.protected_head {
        Some(head) =>
          if removed.contains(head) {
            if event.type_ != "system/message" || removed.length() != 1 {
              raise Invalid(
                "surface replacement cannot shadow the protected system head",
              )
            }
            self.protected_head = Some(event.seq)
          }
        None => ()
      }
      let next : Array[Int] = []
      let mut cursor = 0
      while cursor < first {
        next.push(self.surface[cursor])
        cursor = cursor + 1
      }
      next.push(event.seq)
      cursor = first + removed.length()
      while cursor < self.surface.length() {
        next.push(self.surface[cursor])
        cursor = cursor + 1
      }
      self.surface = next
    }
    None => ()
  }
}

///|
/// Advertise, consume, and settle one tool call.
/// Source: `relationships.ts:167` `tool`.
fn V4Relationships::tool(
  self : V4Relationships,
  event : SessionFormatEvent,
  data : Map[String, Json],
) -> Unit raise SessionFormatError {
  let surface_append = match event.surface_op {
    Some(Append) => true
    _ => false
  }
  if event.type_ == "tool/result" && !surface_append {
    self.require_turn(event.type_)
    return
  }
  self.require_step(event, data)
  if event.type_ == "assistant/message" {
    let message = v4_record(
      data.get("message").unwrap_or(Json::null()),
      "assistant message",
    )
    let content = v4_array(
      message.get("content").unwrap_or(Json::null()),
      "assistant content",
    )
    for value in content {
      let block = v4_record(value, "assistant content block")
      if !(block.get("type") is Some(String("tool-call"))) {
        continue
      }
      let id = v4_text(block.get("id").unwrap_or(Json::null()), "tool call id")
      if self.tools.contains(id) {
        raise Invalid("assistant/message repeats advertised tool call " + id)
      }
      self.tools.set(id, {
        name: block.get("name").unwrap_or(Json::null()),
        arguments: block.get("arguments").unwrap_or(Json::null()),
        started: false,
      })
    }
    return
  }
  let message = if event.type_ == "tool/result" {
    Some(
      v4_record(
        data.get("message").unwrap_or(Json::null()),
        "tool result message",
      ),
    )
  } else {
    None
  }
  let id = match message {
    Some(message) =>
      v4_text(message.get("toolCallId").unwrap_or(Json::null()), "tool call id")
    None => v4_text(data.get("callId").unwrap_or(Json::null()), "tool call id")
  }
  let pending = match self.tools.get(id) {
    Some(pending) => pending
    None =>
      raise Invalid(
        event.type_ + " " + id + " has no advertised tool lifecycle",
      )
  }
  match message {
    None => {
      let name_matches = pending.name ==
        data.get("name").unwrap_or(Json::null())
      let arguments_match = pending.arguments ==
        data.get("arguments").unwrap_or(Json::null())
      if pending.started || !name_matches || !arguments_match {
        raise Invalid(
          "tool/call " + id + " does not match one advertised tool call",
        )
      }
      pending.started = true
    }
    Some(message) => {
      if !pending.started && !not_started_repair(event, data, message, id) {
        raise Invalid(
          "tool/result " + id + " is not the exact TOOL_NOT_STARTED repair",
        )
      }
      self.tools.remove(id)
    }
  }
}

///|
/// Whether one unstarted tool result is the exact not-started repair.
/// Source: `relationships.ts:341` `notStartedRepair`.
fn not_started_repair(
  event : SessionFormatEvent,
  data : Map[String, Json],
  message : Map[String, Json],
  call_id : String,
) -> Bool {
  let error = match
    json_object_or_none(data.get("error").unwrap_or(Json::null())) {
    Some(error) => error
    None => return false
  }
  let name_ok = error.get("name") is Some(String("ToolNotStartedError"))
  let code_ok = error.get("code") is Some(String("TOOL_NOT_STARTED"))
  let is_error = message.get("isError") is Some(True)
  if !name_ok || !code_ok || !is_error || event.source_event_seqs is Some(_) {
    return false
  }
  let message_id = match message.get("id") {
    Some(String(id)) => if id.length() == 0 { return false } else { id }
    _ => return false
  }
  let fork_prefix = "forked-tool-result-" + call_id + "-"
  if message_id.has_prefix(fork_prefix) {
    return true
  }
  let prefix = "interrupted-tool-result-" + call_id + "-"
  let suffix = text_suffix(message_id, prefix.length())
  let content = match message.get("content") {
    Some(Array(content)) => content
    _ => return false
  }
  let block_ok = if content.length() == 1 {
    match json_object_or_none(content[0]) {
      Some(block) => {
        let type_ok = block.get("type") is Some(String("text"))
        let text_ok = match block.get("text") {
          Some(String(text)) =>
            text ==
            "The tool call was interrupted before the Harness recorded it as started. Retry it if it is still needed."
          _ => false
        }
        type_ok && text_ok
      }
      None => false
    }
  } else {
    false
  }
  let suffix_is_decimal = match parse_canonical_decimal(suffix) {
    Some(_) => true
    None => false
  }
  message_id.has_prefix(prefix) &&
  suffix_is_decimal &&
  content.length() == 1 &&
  block_ok
}

///|
/// Validate one PTC dispatch transaction.
/// Source: `relationships.ts:203` `dispatch`.

///|
/// Validate one PTC dispatch transaction.
/// Source: `relationships.ts:203` `dispatch`.
fn V4Relationships::dispatch(
  self : V4Relationships,
  event : SessionFormatEvent,
  data : Map[String, Json],
) -> Unit raise SessionFormatError {
  self.require_turn(event.type_)
  let id = v4_text(
    data.get("subCallId").unwrap_or(Json::null()),
    "PTC subCallId",
  )
  let root = v4_text(
    data.get("rootCallId").unwrap_or(Json::null()),
    "PTC rootCallId",
  )
  let parent = v4_text(
    data.get("parentCallId").unwrap_or(Json::null()),
    "PTC parentCallId",
  )
  let existing = self.dispatches.get(id)
  match existing {
    Some(existing) => {
      let existing_root = string_or_empty(
        existing.data.get("rootCallId").unwrap_or(Json::null()),
      )
      if existing_root != root {
        raise Invalid("PTC dispatch changes its rootCallId")
      }
    }
    None => ()
  }
  if parent != root {
    let parent_root = match self.dispatches.get(parent) {
      Some(parent_dispatch) =>
        string_or_empty(
          parent_dispatch.data.get("rootCallId").unwrap_or(Json::null()),
        )
      None => ""
    }
    if parent_root != root {
      raise Invalid("PTC parentCallId does not belong to rootCallId")
    }
  }
  if event.type_ == "tool/ptc-dispatch-start" {
    match existing {
      Some(_) => raise Invalid("PTC dispatch repeats subCallId")
      None => self.dispatches.set(id, { data, settled: false, })
    }
    return
  }
  let pending = match existing {
    Some(pending) => pending
    None => raise Invalid("PTC dispatch has no unique start")
  }
  if pending.settled {
    raise Invalid("PTC dispatch has no unique start")
  }
  let keys = ["rootCallId", "parentCallId", "name", "arguments"]
  for key in keys {
    if pending.data.get(key) != data.get(key) {
      raise Invalid("PTC dispatch does not match its start")
    }
  }
  pending.settled = true
}

///|
/// Whether one retry record matches the policy chain key.
fn retry_chain_matches(
  item : Map[String, Json],
  data : Map[String, Json],
) -> Bool {
  let mut matches = true
  for key in ["turn", "step", "provider", "policyKey"] {
    if item.get(key) != data.get(key) {
      matches = false
    }
  }
  matches
}

///|
/// Validate one retry scheduling and start pair.
/// Source: `relationships.ts:229` `retry`.
fn V4Relationships::retry(
  self : V4Relationships,
  event : SessionFormatEvent,
  data : Map[String, Json],
) -> Unit raise SessionFormatError {
  let id = v4_text(data.get("retryId").unwrap_or(Json::null()), "retryId")
  let attempt = session_format_count(
    data.get("retry").unwrap_or(Json::null()),
    "retry",
  )
  if event.type_ == "llm/retry-started" {
    let mut scheduled : Map[String, Json]? = None
    for item in self.retries {
      let id_matches = item.get("retryId") is Some(String(item_id)) &&
        item_id == id
      let attempt_matches = match item.get("retry") {
        Some(Number(value, ..)) => value.to_int() == attempt
        _ => false
      }
      if id_matches && attempt_matches {
        scheduled = Some(item)
      }
    }
    let scheduled = match scheduled {
      Some(scheduled) => scheduled
      None =>
        raise Invalid("llm/retry-started pairs no prior scheduled attempt")
    }
    if scheduled.get("turn") != data.get("turn") ||
      scheduled.get("step") != data.get("step") {
      raise Invalid("llm/retry-started changes scheduled coordinates")
    }
    let key = id + "\u{0}" + attempt.to_string()
    if self.started_retries.contains(key) {
      raise Invalid("llm/retry-started repeats one scheduled attempt")
    }
    self.started_retries.push(key)
    return
  }
  let current_step = match self.step {
    Some(step) => step
    None => self.next_step - 1
  }
  let coordinates_ok = match (self.turn, number_field(data, "turn")) {
    (Some(turn), Some(value)) => value == turn.to_double()
    _ => false
  }
  if !coordinates_ok ||
    number_field(data, "step") != Some(current_step.to_double()) {
    raise Invalid("llm/retry does not match the current turn and step")
  }
  if data.get("provider").unwrap_or(Json::null()) != self.provider {
    raise Invalid("llm/retry provider does not match the open request/header")
  }
  let mut prior : Map[String, Json]? = None
  let mut index = self.retries.length() - 1
  while index >= 0 {
    if prior is None && retry_chain_matches(self.retries[index], data) {
      prior = Some(self.retries[index])
    }
    index = index - 1
  }
  let expected_attempt = match prior {
    Some(prior) =>
      session_format_count(
        prior.get("retry").unwrap_or(Json::null()),
        "prior retry",
      ) +
      1
    None => 1
  }
  if attempt != expected_attempt {
    raise Invalid("llm/retry skips its policy attempt sequence")
  }
  let chain_ok = match prior {
    Some(prior) =>
      match prior.get("retryId") {
        Some(String(prior_id)) => prior_id == id
        _ => false
      }
    None => {
      let mut repeats = false
      for item in self.retries {
        if item.get("retryId") is Some(String(item_id)) && item_id == id {
          repeats = true
        }
      }
      !repeats
    }
  }
  if !chain_ok {
    raise Invalid("llm/retry must keep one retryId per policy chain")
  }
  self.retries.push(data)
}

///|
/// Validate one compaction transaction.
/// Source: `relationships.ts:259` `compact`.
fn V4Relationships::compact(
  self : V4Relationships,
  event : SessionFormatEvent,
  data : Map[String, Json],
) -> Unit raise SessionFormatError {
  if event.type_ == "compaction/prune" || event.type_ == "compaction/summary" {
    self.span(event, data)
  }
  if event.type_ == "compaction/prune" {
    return
  }
  if event.type_ == "compaction/start" {
    match self.compaction {
      Some(_) => raise Invalid("compaction/start overlaps an open compaction")
      None => ()
    }
    let owner = nullable_turn(
      data.get("turn").unwrap_or(Json::null()),
      "compaction turn",
    )
    if owner != self.turn {
      raise Invalid("compaction/start does not match the open turn")
    }
    self.compaction = Some({
      id: v4_text(
        data.get("compactionId").unwrap_or(Json::null()),
        "compactionId",
      ),
      command: data.get("sourceCommandId").unwrap_or(Json::null()),
      turn: owner,
      seq: event.seq,
      summarized: false,
    })
    return
  }
  let current = self.compaction_owner(data, event.type_)
  if current.turn != self.turn {
    raise Invalid(event.type_ + " does not match the open turn")
  }
  if event.type_ == "compaction/summary" {
    if current.summarized {
      raise Invalid("compaction/summary repeats")
    }
    current.summarized = true
  } else {
    let turn_ok = match (data.get("turn"), current.turn) {
      (Some(Null), None) => true
      (Some(Number(value, ..)), Some(turn)) => value == turn.to_double()
      _ => false
    }
    if !turn_ok {
      raise Invalid("compaction/end changes its owner turn")
    }
    if !data.contains("error") && !current.summarized {
      raise Invalid("successful compaction/end requires one summary")
    }
    self.compaction = None
  }
}

///|
/// The open compaction a summary, end, or checkpoint names.
/// Source: `relationships.ts:288` `compactionOwner`.
fn V4Relationships::compaction_owner(
  self : V4Relationships,
  data : Map[String, Json],
  subject : String,
) -> V4Compaction raise SessionFormatError {
  let current = match self.compaction {
    Some(current) => current
    None => raise Invalid(subject + " has no matching compaction/start")
  }
  let id_matches = data.get("compactionId") is Some(String(compaction_id)) &&
    compaction_id == current.id
  let command_matches = data.get("sourceCommandId").unwrap_or(Json::null()) ==
    current.command
  if !id_matches || !command_matches {
    raise Invalid(subject + " has no matching compaction/start")
  }
  current
}

///|
/// Validate one compaction shadow span against the current surface.
/// Source: `relationships.ts:297` `span`.
fn V4Relationships::span(
  self : V4Relationships,
  event : SessionFormatEvent,
  data : Map[String, Json],
) -> Unit raise SessionFormatError {
  let range = v4_record(
    data.get("shadowedRange").unwrap_or(Json::null()),
    "compaction shadowedRange",
  )
  let start = index_of_int(
    self.surface,
    v4_earlier(
      range.get("start").unwrap_or(Json::null()),
      event.seq,
      "compaction range start",
    ),
  )
  let end = index_of_int(
    self.surface,
    v4_earlier(
      range.get("end").unwrap_or(Json::null()),
      event.seq,
      "compaction range end",
    ),
  )
  let seqs = v4_array(
    data.get("shadowedSeqs").unwrap_or(Json::null()),
    "compaction shadowedSeqs",
  )
  let exact_span = if start < 0 || end < start {
    false
  } else {
    let span_length = end - start + 1
    if span_length != seqs.length() {
      false
    } else {
      let mut matches = true
      let mut index = 0
      while index < seqs.length() {
        if !is_number(seqs[index], self.surface[start + index]) {
          matches = false
        }
        index = index + 1
      }
      matches
    }
  }
  if !exact_span {
    raise Invalid(
      event.type_ + " shadowedSeqs do not name an exact current surface span",
    )
  }
  match self.protected_head {
    Some(head) =>
      for seq in seqs {
        if is_number(seq, head) {
          raise Invalid("compaction cannot shadow the protected system head")
        }
      }
    None => ()
  }
}

///|
/// Validate title, command, and checkpoint source relationships.
/// Source: `relationships.ts:356` `titleSources`.
fn title_sources(
  events : Array[SessionFormatEvent],
  event : SessionFormatEvent,
  data : Map[String, Json],
  known_event_types : Array[String],
) -> Unit raise SessionFormatError {
  let references = v4_array(
    data.get("messageSeqs").unwrap_or(Json::null()),
    "title messageSeqs",
  )
  if event.type_ == "session/title" {
    let source = v4_record(
      data.get("source").unwrap_or(Json::null()),
      "title source",
    )
    let user_title = source.get("kind") is Some(String("user"))
    if (references.length() == 0) != user_title {
      raise Invalid(
        "session/title messageSeqs must be empty exactly for a user title",
      )
    }
  }
  let seen : Array[Int] = []
  for value in references {
    let seq = v4_earlier(value, event.seq, "title messageSeqs")
    if seq < events.length() {
      let source_event = events[seq]
      let is_human_user = source_event.type_ == "user/message" &&
        known_event_types.contains(source_event.type_)
      let source_is_user = match json_object_or_none(source_event.data) {
        Some(source_data) =>
          match
            json_object_or_none(
              source_data.get("source").unwrap_or(Json::null()),
            ) {
            Some(source) => source.get("kind") is Some(String("user"))
            None => false
          }
        None => false
      }
      if seen.contains(seq) || !is_human_user || !source_is_user {
        raise Invalid(
          event.type_ +
          " messageSeqs must cite distinct earlier human user/message events",
        )
      }
    } else {
      raise Invalid(
        event.type_ +
        " messageSeqs must cite distinct earlier human user/message events",
      )
    }
    seen.push(seq)
  }
  if event.type_ != "session/title-llm-request" {
    return
  }
  let messages = v4_array(
    data.get("messages").unwrap_or(Json::null()),
    "title messages",
  )
  let first_message = v4_record(messages[0], "title message")
  let content = v4_array(
    first_message.get("content").unwrap_or(Json::null()),
    "title content",
  )
  let block_ok = if content.length() == 1 {
    match json_object_or_none(content[0]) {
      Some(block) => block.get("type") is Some(String("text"))
      None => false
    }
  } else {
    false
  }
  let role_ok = first_message.get("role") is Some(String("user"))
  let source_ok = match
    json_object_or_none(first_message.get("source").unwrap_or(Json::null())) {
    Some(source) => source.get("kind") is Some(String("dsh-session-title-llm"))
    None => false
  }
  if references.length() == 0 ||
    messages.length() != 1 ||
    !role_ok ||
    !source_ok ||
    !block_ok {
    raise Invalid(
      "session/title-llm-request messages do not represent messageSeqs",
    )
  }
}

///|
/// Accept one event into the relationship state.
/// Source: `relationships.ts:311` `accept`.
fn V4Relationships::accept(
  self : V4Relationships,
  event : SessionFormatEvent,
) -> Unit raise SessionFormatError {
  if !self.known_event_types.contains(event.type_) ||
    !v4_relationship_type_names.contains(event.type_) {
    return
  }
  let data = v4_record(event.data, event.type_)
  if v4_step_event_type_names.contains(event.type_) {
    self.require_step(event, data)
  }
  if event.type_.has_prefix("turn/") {
    match self.compaction {
      Some(current) =>
        if !self.orphan_compactions.contains(current.seq) {
          raise Invalid(event.type_ + " crosses an open compaction")
        }
      None => ()
    }
  }
  self.fold_surface(event)
  match event.type_ {
    "turn/start" => {
      let expected = match data.get("turn") {
        Some(Number(value, ..)) => value == self.next_turn.to_double()
        _ => false
      }
      if self.turn is Some(_) || !expected {
        raise Invalid("turn/start does not open the expected turn")
      }
      self.turn = Some(self.next_turn)
      self.next_step = 1
      self.tools = Map([])
    }
    "turn/end" => {
      let turn_ok = match (self.turn, number_field(data, "turn")) {
        (Some(turn), Some(value)) => value == turn.to_double()
        _ => false
      }
      if self.turn is None || !turn_ok || self.step is Some(_) {
        raise Invalid("turn/end does not match the open turn with no open step")
      }
      self.close_tools(event.type_)
      self.turn = None
      self.next_turn = self.next_turn + 1
    }
    "step/start" => {
      let turn_ok = match (self.turn, number_field(data, "turn")) {
        (Some(turn), Some(value)) => value == turn.to_double()
        _ => false
      }
      let step_ok = number_field(data, "step") ==
        Some(self.next_step.to_double())
      if self.turn is None || !turn_ok || self.step is Some(_) || !step_ok {
        raise Invalid("step/start does not match the open turn and next step")
      }
      self.step = Some(self.next_step)
    }
    "step/end" => {
      self.require_step(event, data)
      self.close_tools(event.type_)
      self.step = None
      self.next_step = self.next_step + 1
    }
    "assistant/message" | "tool/call" | "tool/result" => self.tool(event, data)
    "developer/message" => self.developer(event, data)
    "request/header" => {
      self.require_turn(event.type_)
      let header = v4_record(
        data.get("header").unwrap_or(Json::null()),
        "request header",
      )
      let config = v4_record(
        header.get("config").unwrap_or(Json::null()),
        "request config",
      )
      self.provider = config.get("provider").unwrap_or(Json::null())
    }
    "request/context" => self.require_turn(event.type_)
    "tool/ptc-dispatch-start" | "tool/ptc-dispatch" =>
      self.dispatch(event, data)
    "llm/retry" | "llm/retry-started" => self.retry(event, data)
    "session/title" | "session/title-llm-request" =>
      title_sources(self.events, event, data, self.known_event_types)
    "command/run" => {
      let id = v4_text(
        data.get("commandId").unwrap_or(Json::null()),
        "commandId",
      )
      if self.commands.contains(id) {
        raise Invalid("command/run repeats commandId " + id)
      }
      self.commands.push(id)
    }
    "command/done" => {
      let id = v4_text(
        data.get("commandId").unwrap_or(Json::null()),
        "commandId",
      )
      if !self.commands.contains(id) {
        raise Invalid("command/done has no prior command/run")
      }
      match data.get("sourceEventSeq") {
        None => ()
        Some(value) => {
          let seq = v4_earlier(value, event.seq, "command sourceEventSeq")
          let source_type = if seq < self.events.length() {
            self.events[seq].type_
          } else {
            ""
          }
          let kind_ok = data.get("kind") is Some(String("success"))
          if !kind_ok ||
            source_type == "command/run" ||
            source_type == "command/done" {
            raise Invalid("command/done has invalid sourceEventSeq")
          }
        }
      }
    }
    "compaction/start"
    | "compaction/summary"
    | "compaction/end"
    | "compaction/prune" => self.compact(event, data)
    "user/message" => {
      let source = v4_record(
        data.get("source").unwrap_or(Json::null()),
        "user message source",
      )
      let is_append = match event.surface_op {
        Some(Append) => true
        _ => false
      }
      if !is_append && source.get("kind") is Some(String("compact-checkpoint")) {
        let _ = self.compaction_owner(source, "compaction checkpoint")
      }
    }
    "session/end-seed" => self.compaction = None
    _ => ()
  }
}

///|
/// Validate native v4 lifecycle and ownership facts without rewriting any
/// event.
/// Source: `relationships.ts:382` `assertV4LifecycleRelationships`.
pub fn assert_v4_lifecycle_relationships(
  artifact : SessionFormatArtifact,
  known_event_types : Array[String],
) -> Result[Unit, SessionFormatError] {
  Ok(assert_v4_lifecycle_relationships_raise(artifact, known_event_types)) catch {
    error => Err(error)
  }
}

///|
/// The raising body of `assert_v4_lifecycle_relationships`.
fn assert_v4_lifecycle_relationships_raise(
  artifact : SessionFormatArtifact,
  known_event_types : Array[String],
) -> Unit raise SessionFormatError {
  let state = V4Relationships::new(artifact, known_event_types)
  for event in artifact.events {
    state.accept(event)
  }
}
