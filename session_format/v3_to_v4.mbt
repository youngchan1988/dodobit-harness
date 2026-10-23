// The v3 -> v4 stage: source rewriting, tool-result lifting, interrupted-turn
// repair, reference renumbering, and historical catalog completion.
//
// Ported from deepseek-harness
// `packages/session/session-format-v3-to-v4/src/{migration.ts,facts.ts,extension-identities.ts}`
// (175 + 93 + 79 lines).
//
// Deviations from the TS source, all deliberate:
// - `SessionFormatMigration.createStage` takes only the stage input, while the
//   TS `createSessionFormatV3ToV4(children)` closes over its evidence. The port
//   keeps the same separation: `create_session_format_v3_to_v4(children)`
//   validates the evidence and returns a migration value whose `create_stage`
//   closes over it. The evidence-free `sessionFormatV3ToV4` declaration is not
//   exposed, because a stage without explicit children must refuse to run and
//   nothing in this build needs it.
// - `migrate_v3_artifact_to_v4` is the whole-artifact entry point the stage
//   plan fixes. It runs one stage over the decoded artifact, so the caller
//   never has to thread a collector. The streaming form stays available through
//   the migration value for the chain.
// - `validateTargetHeader` in TS is `assertReleasedV4Header`, which lives in
//   the v4 admission module (`validation.ts`, stage A10.3). Until that module
//   lands, the port validates what the edge itself changes: the target version.
//   Every other v4 header rule is a rule the v3 header already passed.
// - `merge` / spread semantics have no identity counterpart: the port copies
//   the record it changes and leaves the source event untouched.
// - Catalog facts stay `Map[String, Json]` records rather than structs: they
//   are echoed into the emitted `subagent/catalog` payload verbatim, including
//   extension members the port does not interpret.

///|
/// First-party event names understood by the released v3 reader, independent of
/// the installed writer. Source: `extension-identities.ts:9`
/// `RELEASED_V3_EVENT_TYPES`; the list is historical and must not inherit
/// additions from the current Session vocabulary.
let released_v3_event_type_names : Array[String] = [
  "agent-preset/selected", "agent/inbox/spliced", "approval/asked", "approval/decided",
  "approval/policy", "assistant/attempt", "assistant/message", "command/done", "command/run",
  "compaction/end", "compaction/prune", "compaction/start", "compaction/summary",
  "deliverables/presented", "feedback/message-delete", "feedback/message-put", "feedback/record",
  "goal/change", "hook/invoked", "hook/result", "image/offload", "llm/retry", "llm/retry-started",
  "model/selection", "permission/preset", "plan/mode", "request/context", "request/header",
  "sandbox/mode", "schedule/change", "session-log-deepseek/delivery-accepted", "session/end-seed",
  "session/title", "session/title-llm-request", "step/end", "step/start", "subagent/catalog",
  "subagent/descriptor", "subagent/model-selection-policy", "system/message", "team/member",
  "team/message/delivered", "team/message/queued", "team/task", "todo/write", "tool-workflow/agent-end",
  "tool-workflow/agent-start", "tool-workflow/run-end", "tool-workflow/run-start",
  "tool/call", "tool/ptc-dispatch", "tool/ptc-dispatch-start", "tool/result", "turn/end",
  "turn/start", "user/message", "web/deepseek-search-llm-request", "workspace/changes",
]

///|
/// The released v3 event vocabulary, as a copy.
pub fn released_v3_event_types() -> Array[String] {
  released_v3_event_type_names.copy()
}

///|
/// Keep unknown ignorable events opaque after header promotion.
/// Source: `extension-identities.ts:64` `namespaceV3OpaqueEvent`.
pub fn namespace_v3_opaque_event(
  event : SessionFormatEvent,
) -> SessionFormatEvent {
  if event.ignorable && !released_v3_event_type_names.contains(event.type_) {
    { ..event, type_: "plugin:" + event.type_, }
  } else {
    event
  }
}

///|
/// Compare two strings by code unit, the ordering JavaScript's `<` uses.
fn compare_code_units(left : String, right : String) -> Int {
  let shared = if left.length() < right.length() {
    left.length()
  } else {
    right.length()
  }
  let mut index = 0
  while index < shared {
    let left_unit = left[index].to_int()
    let right_unit = right[index].to_int()
    if left_unit != right_unit {
      return if left_unit < right_unit { -1 } else { 1 }
    }
    index = index + 1
  }
  if left.length() < right.length() {
    -1
  } else if left.length() > right.length() {
    1
  } else {
    0
  }
}

///|
/// The numeric member of one record, or `0.0` when it is absent.
fn record_number(record : Map[String, Json], key : String) -> Double {
  json_number_or_none(record.get(key).unwrap_or(Json::null())).unwrap_or(0.0)
}

///|
/// The string member of one record, or `""` when it is absent.
fn record_string(record : Map[String, Json], key : String) -> String {
  json_string_or_none(record.get(key).unwrap_or(Json::null())).unwrap_or("")
}

///|
/// Order child evidence by `(childCreatedAt, childId)`.
/// Source: `migration.ts:75` `candidates` comparator.
fn compare_catalog_sources(
  left : Map[String, Json],
  right : Map[String, Json],
) -> Int {
  let left_time = record_number(left, "childCreatedAt")
  let right_time = record_number(right, "childCreatedAt")
  if left_time < right_time {
    -1
  } else if left_time > right_time {
    1
  } else {
    compare_code_units(
      record_string(left, "childId"),
      record_string(right, "childId"),
    )
  }
}

///|
/// Sort a copy of the evidence with the deterministic comparator above.
fn sort_catalog_sources(
  sources : Array[Map[String, Json]],
) -> Array[Map[String, Json]] {
  let sorted : Array[Map[String, Json]] = []
  for source in sources {
    let mut index = sorted.length()
    while index > 0 && compare_catalog_sources(sorted[index - 1], source) > 0 {
      index = index - 1
    }
    sorted.insert(index, source)
  }
  sorted
}

// ---------------------------------------------------------------------------
// Catalog facts

///|
/// Validate the historical fields used for catalog membership without
/// interpreting extensions.
/// Source: `facts.ts:65` `catalogFact`.
pub fn catalog_fact(
  value : Json,
  subject? : String,
) -> Result[Map[String, Json], SessionFormatError] {
  Ok(catalog_fact_raise(value, subject)) catch {
    error => Err(error)
  }
}

///|
/// The raising body of `catalog_fact`.
fn catalog_fact_raise(
  value : Json,
  subject : String?,
) -> Map[String, Json] raise SessionFormatError {
  let label = match subject {
    Some(subject) => subject
    None => "subagent/catalog"
  }
  let fact = match json_object_or_none(value) {
    Some(fact) => fact
    None =>
      raise Invalid(label + " requires a supported versioned catalog fact")
  }
  let version = json_number_or_none(fact.get("version").unwrap_or(Json::null()))
  let mode = record_string(fact, "mode")
  let supported_version = version == Some(0.0) ||
    version == Some(1.0) ||
    version == Some(2.0)
  let supported_mode = ["continuable", "one-shot", "external", "unknown"].contains(
    mode,
  )
  let version_is_two = version == Some(2.0)
  let has_string_label = match fact.get("label") {
    Some(String(_)) => true
    _ => false
  }
  let label_is_string = match fact.get("label") {
    None => true
    Some(String(_)) => true
    Some(_) => false
  }
  let child_id_is_string = match fact.get("childId") {
    Some(String(_)) => true
    _ => false
  }
  let supported = supported_version &&
    supported_mode &&
    child_id_is_string &&
    version_is_two == (mode == "external") &&
    !(version == Some(0.0) && mode == "unknown") &&
    (mode != "continuable" || has_string_label) &&
    label_is_string
  if !supported {
    raise Invalid(label + " requires a supported versioned catalog fact")
  }
  let _ = session_format_count(
    fact.get("childCreatedAt").unwrap_or(Json::null()),
    "catalog child creation time",
  )
  fact
}

///|
/// Validate supplemental child evidence supplied across the migration JSON
/// interface. Source: `facts.ts:43` `childCatalogSource`.
pub fn child_catalog_source(
  value : Json,
) -> Result[Map[String, Json], SessionFormatError] {
  Ok(child_catalog_source_raise(value)) catch {
    error => Err(error)
  }
}

///|
/// The raising body of `child_catalog_source`.
fn child_catalog_source_raise(
  value : Json,
) -> Map[String, Json] raise SessionFormatError {
  let source = match json_object_or_none(value) {
    Some(source) => source
    None =>
      raise Unsupported(
        "catalog migration requires historical child identity and descriptor evidence",
      )
  }
  let has_child_id = match source.get("childId") {
    Some(String(_)) => true
    _ => false
  }
  if !has_child_id || !source.contains("descriptor") {
    raise Unsupported(
      "catalog migration requires historical child identity and descriptor evidence",
    )
  }
  let _ = session_format_count(
    source.get("childCreatedAt").unwrap_or(Json::null()),
    "catalog child creation time",
  )
  let _ = session_format_count(
    source.get("descriptorCount").unwrap_or(Json::null()),
    "child descriptor count",
  )
  source
}

///|
/// Name the child and its optional storage-owned location in a diagnostic.
/// Source: `facts.ts:88` `childCatalogSubject`.
pub fn child_catalog_subject(source : Map[String, Json]) -> String {
  let id = record_string(source, "childId")
  match source.get("sourcePath") {
    Some(String(path)) => "Session " + id + " (raw log: " + path + ")"
    _ => "Session " + id
  }
}

///|
/// Interpret only the discovery fields of known historical descriptors.
/// Source: `facts.ts:57` `childCatalogFact`.
///
/// Returns `None` when the evidence carries no exactly-one supported own
/// descriptor, which is the "membership without a usable descriptor" case the
/// catalog backfills as `unknown`.
pub fn child_catalog_fact(
  source : Map[String, Json],
) -> Result[Map[String, Json]?, SessionFormatError] {
  Ok(child_catalog_fact_raise(source)) catch {
    error => Err(error)
  }
}

///|
/// The raising body of `child_catalog_fact`.
fn child_catalog_fact_raise(
  source : Map[String, Json],
) -> Map[String, Json]? raise SessionFormatError {
  let id = record_string(source, "childId")
  let descriptor = source.get("descriptor").unwrap_or(Json::null())
  let count = json_number_or_none(
    source.get("descriptorCount").unwrap_or(Json::null()),
  )
  if count != Some(1.0) {
    return None
  }
  let record = match json_object_or_none(descriptor) {
    Some(record) => record
    None => return None
  }
  let descriptor_version = json_number_or_none(
    record.get("version").unwrap_or(Json::null()),
  )
  let known = descriptor_version == Some(1.0) ||
    descriptor_version == Some(2.0) ||
    descriptor_version == Some(3.0)
  if !known {
    return None
  }
  let subject = child_catalog_subject(source)
  match record.get("provider") {
    Some(String(_)) => ()
    _ =>
      raise Unsupported(
        subject + " has an invalid subagent descriptor provider",
      )
  }
  let mode = record_string(record, "mode")
  if descriptor_version != Some(1.0) &&
    mode != "continuable" &&
    mode != "one-shot" {
    raise Unsupported(subject + " has an invalid subagent descriptor mode")
  }
  let fact : Map[String, Json] = {
    "version": json_int(0),
    "childId": Json::string(id),
    "childCreatedAt": source.get("childCreatedAt").unwrap_or(Json::null()),
    "mode": Json::string(
      if descriptor_version == Some(1.0) {
        "continuable"
      } else {
        mode
      },
    ),
  }
  if record.contains("label") {
    fact["label"] = record.get("label").unwrap_or(Json::null())
  }
  Some(catalog_fact_raise(Json::object(fact), Some(subject)))
}

///|
/// Collect a child's own descriptor without requiring one before its parent
/// catalog is read. Source: `facts.ts:12` `historicalChildCatalogSource`.
pub fn historical_child_catalog_source(
  artifact : SessionFormatArtifact,
) -> Result[Map[String, Json], SessionFormatError] {
  Ok(historical_child_catalog_source_raise(artifact)) catch {
    error => Err(error)
  }
}

///|
/// The raising body of `historical_child_catalog_source`.
fn historical_child_catalog_source_raise(
  artifact : SessionFormatArtifact,
) -> Map[String, Json] raise SessionFormatError {
  let header = artifact.header
  if header.origin != Some("subagent") || header.parent_session is None {
    raise Unsupported(
      "catalog migration requires a subagent child with a direct parent",
    )
  }
  let descriptors : Array[Json] = []
  for event in artifact.events {
    if event.type_ == "subagent/descriptor" &&
      event.seq >= artifact.inherited_event_count {
      descriptors.push(event.data)
    }
  }
  let descriptor = if descriptors.length() > 0 {
    descriptors[0]
  } else {
    Json::null()
  }
  let source : Map[String, Json] = {
    "childId": Json::string(header.id),
    "childCreatedAt": json_int(header.created_at),
    "descriptorCount": json_int(descriptors.length()),
    "descriptor": descriptor,
  }
  let _ = child_catalog_fact_raise(source)
  source
}

// ---------------------------------------------------------------------------
// Delivery markers

///|
/// Validate delivery generation and active-generation coordinates before
/// evaluating ownership. Source: `validation.ts:112` `validateDeliveryAccepted`.
///
/// Returns the active delivery's Session id, or `None` for other events and
/// other generations.
fn validate_released_delivery(
  event : SessionFormatEvent,
  current_version : Int,
) -> String? raise SessionFormatError {
  if event.type_ != "session-log-deepseek/delivery-accepted" {
    return None
  }
  let data = match json_object_or_none(event.data) {
    Some(data) => data
    None => raise Invalid("delivery-accepted data must be an object")
  }
  let version = session_format_count(
    data.get("sessionFormatVersion").unwrap_or(json_int(0)),
    "delivery sessionFormatVersion",
  )
  if version != current_version {
    return None
  }
  let through_seq = session_format_count(
    data.get("throughSeq").unwrap_or(Json::null()),
    "delivery throughSeq",
  )
  if through_seq >= event.seq {
    raise Invalid("delivery throughSeq must precede its marker")
  }
  match data.get("sessionId") {
    Some(String(id)) =>
      if id.length() == 0 {
        raise Invalid("delivery requires a nonempty Session id")
      } else {
        Some(id)
      }
    _ => raise Invalid("delivery requires a nonempty Session id")
  }
}

// ---------------------------------------------------------------------------
// The stage

///|
/// Mutable state of one v3 -> v4 stage. One instance per restore; nothing is
/// shared between two stages, which is what keeps interleaved restores
/// independent.
priv struct ReleasedV3ToV4Stage {
  source_header : SessionFormatHeader
  source_inherited_event_count : Int?
  candidates : Array[Map[String, Json]]
  catalogs : Array[Json]
  mut cut : Int?
  mut source_cut : Int?
  mapping : Array[Int]
  mut turn : Int?
  mut step_open : Bool
  mut next_turn_spliced : Bool
  mut next_seq : Int
  mut time : Int
  mut foreign_delivery_seq : Int?
  header_inherited_event_count : Int?
}

///|
/// Build one stage over the supplied child evidence and source header.
/// Source: `migration.ts:64` `ReleasedV3ToV4Stage` constructor.
fn ReleasedV3ToV4Stage::create(
  input : SessionFormatStageInput,
  children : Array[Json],
) -> ReleasedV3ToV4Stage raise SessionFormatError {
  let sources : Array[Map[String, Json]] = []
  for child in children {
    sources.push(child_catalog_source_raise(child))
  }
  let cut = if input.source_header.is_seeded { None } else { Some(0) }
  {
    source_header: input.source_header,
    source_inherited_event_count: input.source_inherited_event_count,
    candidates: sort_catalog_sources(sources),
    catalogs: [],
    cut,
    source_cut: cut,
    mapping: [],
    turn: None,
    step_open: false,
    next_turn_spliced: false,
    next_seq: 0,
    time: input.source_header.created_at,
    foreign_delivery_seq: None,
    header_inherited_event_count: cut,
  }
}

///|
/// Observe one source event's turn/step state and report the turn a
/// next-turn restart interrupted.
/// Source: `migration.ts:126` `observeRestart`.
fn ReleasedV3ToV4Stage::observe_restart(
  self : ReleasedV3ToV4Stage,
  event : SessionFormatEvent,
) -> Int? {
  let data = json_object_or_none(event.data)
  let mut interrupted : Int? = None
  if event.type_ == "turn/start" && !self.step_open && self.next_turn_spliced {
    match (self.turn, data) {
      (Some(turn), Some(data)) =>
        if record_number(data, "turn") == (turn + 1).to_double() {
          interrupted = Some(turn)
        }
      _ => ()
    }
  }
  let spliced = match data {
    Some(data) =>
      event.type_ == "agent/inbox/spliced" &&
      record_string(data, "target") == "next-turn" &&
      (match data.get("inserted") {
        Some(Array(inserted)) => inserted.length() > 0
        _ => false
      })
    None => false
  }
  self.next_turn_spliced = spliced
  if event.type_ == "turn/start" {
    match data {
      Some(data) =>
        match json_number_or_none(data.get("turn").unwrap_or(Json::null())) {
          Some(turn) => self.turn = Some(turn.to_int())
          None => ()
        }
      None => ()
    }
  } else if event.type_ == "turn/end" {
    // Target validation refuses a turn boundary that crosses an open step, so
    // only `step/*` clears `step_open`.
    self.turn = None
  } else if event.type_ == "step/start" {
    self.step_open = true
  } else if event.type_ == "step/end" {
    self.step_open = false
  }
  interrupted
}

///|
/// Transform one source event, emitting every settled target event.
/// Source: `migration.ts:86` `transformEvent`.
fn ReleasedV3ToV4Stage::transform_event_raise(
  self : ReleasedV3ToV4Stage,
  event : SessionFormatEvent,
  context : SessionFormatContext,
) -> Unit raise SessionFormatError {
  if event.seq != self.mapping.length() {
    raise Invalid("V3 source events must be dense")
  }
  let interrupted = self.observe_restart(event)
  match interrupted {
    Some(turn) => {
      let data : Map[String, Json] = {
        "turn": json_int(turn),
        "reason": Json::object({ "kind": Json::string("interrupted") }),
      }
      (context.emit_event)({
        type_: "turn/end",
        seq: self.next_seq,
        time: event.time,
        data: Json::object(data),
        ignorable: false,
        source_event_seqs: None,
        surface_op: None,
      })
      self.next_seq = self.next_seq + 1
    }
    None => ()
  }
  let target_seq = self.next_seq
  self.next_seq = self.next_seq + 1
  self.time = event.time
  let data = json_object_or_none(event.data)
  let inherited_marker = match data {
    Some(data) =>
      match data.get("inherited") {
        Some(True) => true
        _ => false
      }
    None => false
  }
  if event.type_ == "session/end-seed" && inherited_marker {
    if !self.source_header.is_seeded {
      raise Invalid(
        "unseeded format v3 Session contains an inherited end-seed marker",
      )
    }
    self.source_cut = Some(event.seq)
    self.cut = Some(target_seq)
    self.catalogs.clear()
  } else if event.type_ == "subagent/catalog" {
    self.catalogs.push(event.data)
  }
  let delivery_id = validate_released_delivery(event, 3)
  if event.type_ == "session-log-deepseek/delivery-accepted" {
    match data {
      Some(data) =>
        if data.get("sessionFormatVersion") == Some(json_int(4)) {
          raise Unsupported("format v3 delivery marker claims target format v4")
        }
      None => ()
    }
    match delivery_id {
      Some(id) =>
        if id != self.source_header.id {
          self.foreign_delivery_seq = Some(event.seq)
        }
      None => ()
    }
  }
  let namespaced = namespace_v3_opaque_event(event)
  if namespaced.type_ != event.type_ {
    // Unknown ignorable events keep their unvalidated envelope references: v3
    // admission never checked `sourceEventSeqs` or `surfaceOp` on them and
    // native v4 does not interpret either, so only `seq` moves.
    self.mapping.push(target_seq)
    (context.emit_event)({ ..namespaced, seq: target_seq, })
    return
  }
  if !released_v3_event_type_names.contains(event.type_) {
    raise Unsupported(
      "format v3 contains unknown event type " +
      json_quote(event.type_) +
      " at seq " +
      event.seq.to_string(),
    )
  }
  let remapped = remap_v3_references_raise(event, target_seq, self.mapping)
  self.mapping.push(target_seq)
  let rewritten = map_event_messages_raise(remapped, fn(message) {
    Ok(rewrite_v3_message_sources_raise(message, event.seq)) catch {
      error => Err(error)
    }
  })
  let lifted = lift_tool_result_raise(rewritten)
  (context.emit_event)(migrate_v3_event_content_raise(lifted))
}

///|
/// Settle the stage and return the exact target inherited cut.
/// Source: `migration.ts:140` `finish`.
fn ReleasedV3ToV4Stage::finish_raise(
  self : ReleasedV3ToV4Stage,
  context : SessionFormatContext,
) -> Int raise SessionFormatError {
  let cut = match self.cut {
    Some(cut) => cut
    None =>
      raise Invalid(
        "V3 inherited event count must be a non-negative safe integer",
      )
  }
  let source_cut = match self.source_cut {
    Some(source_cut) => source_cut
    None =>
      raise Invalid(
        "V3 source inherited event count must be a non-negative safe integer",
      )
  }
  // Catalog payloads belong to this Session only after the final inherited cut.
  let existing_catalogs : Map[String, Map[String, Json]] = Map([])
  for data in self.catalogs {
    let fact = catalog_fact_raise(data, None)
    let id = record_string(fact, "childId")
    if existing_catalogs.contains(id) {
      raise Unsupported("duplicate catalog child " + id)
    }
    existing_catalogs[id] = fact
  }
  match self.source_inherited_event_count {
    Some(count) =>
      if source_cut != count {
        raise Invalid(
          "format v3 inherited cut disagrees with its source marker",
        )
      }
    None => ()
  }
  match self.foreign_delivery_seq {
    Some(seq) =>
      if self.source_header.parent_session is None || seq >= source_cut {
        raise Invalid(
          "current-generation delivery marker names the wrong Session",
        )
      }
    None => ()
  }
  for source in self.candidates {
    let id = record_string(source, "childId")
    let fact = child_catalog_fact_raise(source)
    match existing_catalogs.get(id) {
      Some(existing) => {
        if existing.get("childCreatedAt") != source.get("childCreatedAt") {
          raise Unsupported(
            child_catalog_subject(source) + " conflicts with its parent catalog",
          )
        }
        match fact {
          Some(fact) =>
            if existing.get("mode") != fact.get("mode") ||
              existing.get("label") != fact.get("label") {
              raise Unsupported(
                child_catalog_subject(source) +
                " conflicts with its parent catalog",
              )
            }
          None => ()
        }
      }
      None => {
        let entry = match fact {
          Some(fact) => fact
          None => {
            let entry : Map[String, Json] = {
              "version": json_int(1),
              "childId": Json::string(id),
              "childCreatedAt": source
              .get("childCreatedAt")
              .unwrap_or(Json::null()),
              "mode": Json::string("unknown"),
            }
            entry
          }
        }
        existing_catalogs[id] = entry
        (context.emit_event)({
          type_: "subagent/catalog",
          seq: self.next_seq,
          time: self.time,
          data: Json::object(entry),
          ignorable: false,
          source_event_seqs: None,
          surface_op: None,
        })
        self.next_seq = self.next_seq + 1
      }
    }
  }
  cut
}

///|
/// Bind one parent's historical child evidence to its v3 -> v4 migration.
/// Source: `migration.ts:44` `createSessionFormatV3ToV4`.
///
/// `children` is the complete evidence and is retained unchanged for the
/// lifetime of the migration; an empty array declares no children.
pub fn create_session_format_v3_to_v4(
  children : Array[Json],
) -> Result[SessionFormatMigration, SessionFormatError] {
  Ok(create_session_format_v3_to_v4_raise(children)) catch {
    error => Err(error)
  }
}

///|
/// The raising body of `create_session_format_v3_to_v4`.
fn create_session_format_v3_to_v4_raise(
  children : Array[Json],
) -> SessionFormatMigration raise SessionFormatError {
  // Validate the evidence eagerly: a malformed child fact is a property of the
  // declaration, not of the Session that happens to be restored first.
  for child in children {
    let _ = child_catalog_source_raise(child)
  }
  {
    name: "@deepseek-ai/dsh-session-format-v3-to-v4",
    from_version: 3,
    to_version: 4,
    migrate_header: fn(header) {
      Ok(migrate_header_raise(header)) catch {
        error => Err(error)
      }
    },
    create_stage: fn(input) {
      Ok(create_stage_raise(input, children)) catch {
        error => Err(error)
      }
    },
    validate_target_header: fn(header) {
      if header.version == 4 {
        Ok(())
      } else {
        Err(Invalid("expected format v4 header"))
      }
    },
  }
}

///|
/// Promote one released v3 header to v4 without touching any other member.
/// Source: `migration.ts:22` `migrateHeader`.
fn migrate_header_raise(
  header : SessionFormatHeader,
) -> SessionFormatHeader raise SessionFormatError {
  let _ = assert_released_v3_header_raise(header)
  { ..header, version: 4, }
}

///|
/// The raising body of the declaration's `create_stage`.
fn create_stage_raise(
  input : SessionFormatStageInput,
  children : Array[Json],
) -> SessionFormatStage raise SessionFormatError {
  let stage = ReleasedV3ToV4Stage::create(input, children)
  {
    header_inherited_event_count: stage.header_inherited_event_count,
    transform_event: fn(event, context) {
      Ok(stage.transform_event_raise(event, context)) catch {
        error => Err(error)
      }
    },
    finish: fn(context) {
      Ok(stage.finish_raise(context)) catch {
        error => Err(error)
      }
    },
  }
}

///|
/// Migrate one detached released v3 artifact to v4.
///
/// `children` carries the parent's historical child evidence, each item
/// validated as `child_catalog_source` and ordered by `(childCreatedAt,
/// childId)`. An empty array declares no children; the directory is never
/// scanned.
pub fn migrate_v3_artifact_to_v4(
  artifact : SessionFormatArtifact,
  children : Array[Json],
) -> Result[SessionFormatArtifact, SessionFormatError] {
  Ok(migrate_v3_artifact_to_v4_raise(artifact, children)) catch {
    error => Err(error)
  }
}

///|
/// The raising body of `migrate_v3_artifact_to_v4`.
fn migrate_v3_artifact_to_v4_raise(
  artifact : SessionFormatArtifact,
  children : Array[Json],
) -> SessionFormatArtifact raise SessionFormatError {
  let migration = create_session_format_v3_to_v4_raise(children)
  let target_header = migrate_header_raise(artifact.header)
  let stage = match
    (migration.create_stage)({
      source_header: artifact.header,
      target_header,
      source_inherited_event_count: Some(artifact.inherited_event_count),
      source_kind: Decoded,
    }) {
    Ok(stage) => stage
    Err(error) => raise error
  }
  let events : Array[SessionFormatEvent] = []
  let context : SessionFormatContext = {
    emit_event: fn(event) { events.push(event) },
  }
  for event in artifact.events {
    match (stage.transform_event)(event, context) {
      Ok(_) => ()
      Err(error) => raise error
    }
  }
  let cut = match (stage.finish)(context) {
    Ok(cut) => cut
    Err(error) => raise error
  }
  { header: target_header, inherited_event_count: cut, events, }
}
