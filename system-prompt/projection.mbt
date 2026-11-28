// Committed system sections and pending compaction recovery folded from the
// Session log.
//
// Ported from deepseek-harness `packages/core/system-prompt/src/projection.ts`
// (73 lines: `CommittedSection`, `SectionAdmissions`, the `stateSchema`, the
// `apply` fold, and `sectionAdmissionsDefinition`).
//
// # Deviations from the TS source, all deliberate
//
// **State is JSON, not a typed cell.** The port's `ProjectionDefinition`
// carries `Json` state and a `(Json) -> Result[Unit, String]` schema
// (`session_projection/types.mbt`), because TS's merge-extensible state table
// has no MoonBit counterpart. The typed shape this file owns is
// `SectionAdmissions`; `section_admissions_to_json` /
// `section_admissions_from_json` are the codec at that seam, and the
// definition's `apply` decodes, folds, and re-encodes only when the fold
// changed something — an unchanged event returns the original JSON value so
// the registry's identity check still suppresses downstream work.
//
// **The zod schema becomes a validating decoder.** `z.object` both validates
// and normalizes; the port's schema only accepts or rejects (see
// `session_projection/types.mbt`'s file header), so persistence keeps exactly
// the values this producer wrote.
//
// **An unknown compaction event is an `Extension`.** The session port does not
// model `compaction/summary` in `SessionEventData`; the compaction engine
// writes it as `@session.Extension("compaction/summary", …)` (`abi/
// compaction.mbt`). The fold recognises that same event name, which is what the
// TS `event.type` comparison sees.
//
// **A committed order is the log's integer placement.** Stage 2 narrowed
// `SystemPromptSectionState`'s `order` to `Int`, so this fold stores what the
// log carries. Admission compares that projection with the registered double;
// a fractional order is part of the stage-2 vocabulary narrowing, not a new
// one here.
//
// **A malformed block index reads as empty text.** TS casts the content block
// and would throw on a non-text index; the comment there says the Session
// validates persisted indices and same-process writers are text-only. The
// typed port has no cast path, so an index that names a non-text block
// contributes nothing instead of failing a fold that has no raise channel.

///|
/// Effective instructions contributed by one source.
/// Source: `projection.ts:10-14` `CommittedSection`.
pub(all) struct CommittedSection {
  /// Stable registration name.
  name : String
  /// The log's canonical placement for the source.
  order : Int
  /// The source's instruction text, as recorded in the message.
  text : String
}

///|
/// Committed system instructions recovered from the Session log.
/// Source: `projection.ts:16-22` `SectionAdmissions`.
pub(all) struct SectionAdmissions {
  /// Effective sources, in their admitted order.
  sections : Array[CommittedSection]
  /// Whether the effective prompt is an exclusive complete prompt.
  complete : Bool
  /// Whether a compaction or a system message without `source.sections` still
  /// requires a full reset.
  needs_rebuild : Bool
}

///|
/// The projection key this unit owns.
/// Source: `projection.ts:68` — `key: 'systemSections'`.
pub let system_sections_key : String = "systemSections"

///|
/// The persisted-cache version of `SectionAdmissions`.
/// Source: `projection.ts:70` — `stateVersion: 4`.
pub let system_sections_state_version : Int = 4

///|
/// No committed instructions and no pending rebuild.
/// Source: `projection.ts:32-34` `emptyState`.
pub fn empty_section_admissions() -> SectionAdmissions {
  { sections: [], complete: false, needs_rebuild: false, }
}

///|
/// The `text` block at `index`, or empty text when the index names another
/// block kind or no block at all.
/// Source: `projection.ts:36-39` `textAt`.
fn text_at(message : @llm.Message, index : Int) -> String {
  match message.content.get(index) {
    Some(@llm.Text(block)) => block.text
    _ => ""
  }
}

///|
/// Fold one committed event into the typed state, or `None` when this event
/// leaves the state unchanged.
/// Source: `projection.ts:41-65` `apply`.
fn apply_section_admissions(
  state : SectionAdmissions,
  event : @session.SessionEvent,
) -> SectionAdmissions? {
  if event.event_type() == "compaction/summary" {
    // Source: `projection.ts:45-47` — a pending rebuild is already the state
    // compaction asks for.
    if state.needs_rebuild {
      return None
    }
    return Some({ ..state, needs_rebuild: true, })
  }
  let message = match event.data {
    @session.SystemMessage(data) => data.message
    _ => return None
  }
  let source = match message.source {
    @llm.SystemPrompt(source) => source
    _ => return None
  }
  // Earlier releases, format migrations, and importers write whole prompts or
  // placeholders without sections. Source: `projection.ts:52-54`.
  let sections = match source.sections {
    None => return Some({ sections: [], complete: false, needs_rebuild: true, })
    Some(sections) => sections
  }
  // Source: `projection.ts:55` — an empty non-reset write admits nothing.
  if !source.reset && sections.length() == 0 {
    return None
  }
  let committed : Map[String, CommittedSection] = Map([])
  if !source.reset {
    for section in state.sections {
      committed[section.name] = section
    }
  }
  for section in sections {
    match section.state {
      @llm.Retired => {
        let _ = committed.remove(section.name)
      }
      @llm.Active(order, content_index) =>
        committed[section.name] = {
          name: section.name,
          order,
          text: text_at(message, content_index),
        }
    }
  }
  let next : Array[CommittedSection] = []
  for entry in map_entries(committed) {
    next.push(entry.1)
  }
  Some({
    sections: next,
    complete: source.complete,
    // Only the reset that ends a rebuild is written while one is pending.
    // Source: `projection.ts:59-63`.
    needs_rebuild: if source.reset {
      false
    } else {
      state.needs_rebuild
    },
  })
}

///|
/// Encode the typed state in the producer's object shape: `sections` as
/// `{name, order, text}` records in order, then `complete`, then
/// `needsRebuild`.
/// Source: `projection.ts:24-28` `stateSchema`.
pub fn section_admissions_to_json(state : SectionAdmissions) -> Json {
  let sections : Array[Json] = []
  for section in state.sections {
    sections.push(
      Json::object({
        "name": Json::string(section.name),
        "order": Json::number(section.order.to_double()),
        "text": Json::string(section.text),
      }),
    )
  }
  Json::object({
    "sections": Json::array(sections),
    "complete": Json::boolean(state.complete),
    "needsRebuild": Json::boolean(state.needs_rebuild),
  })
}

///|
/// Decode the persisted state, rejecting a value the producer could not have
/// written.
/// Source: `projection.ts:24-28` `stateSchema` — this is the same field set,
/// with the port's accept-or-reject schema contract.
pub fn section_admissions_from_json(
  value : Json,
) -> Result[SectionAdmissions, String] {
  let fields = match value {
    Json::Object(fields) => fields
    _ => return Err("systemSections state must be an object")
  }
  let raw_sections = match fields.get("sections") {
    Some(Json::Array(sections)) => sections
    Some(_) => return Err("systemSections.sections must be an array")
    None => return Err("systemSections.sections must be an array")
  }
  let complete = match fields.get("complete") {
    Some(Json::True) => true
    Some(Json::False) => false
    _ => return Err("systemSections.complete must be a boolean")
  }
  let needs_rebuild = match fields.get("needsRebuild") {
    Some(Json::True) => true
    Some(Json::False) => false
    _ => return Err("systemSections.needsRebuild must be a boolean")
  }
  let sections : Array[CommittedSection] = []
  for raw in raw_sections {
    let record = match raw {
      Json::Object(record) => record
      _ => return Err("systemSections.sections entries must be objects")
    }
    let name = match record.get("name") {
      Some(Json::String(name)) => name
      _ => return Err("systemSections section name must be a string")
    }
    let order = match record.get("order") {
      Some(Json::Number(number, ..)) => number.to_int()
      _ => return Err("systemSections section order must be a number")
    }
    let text = match record.get("text") {
      Some(Json::String(text)) => text
      _ => return Err("systemSections section text must be a string")
    }
    sections.push({ name, order, text, })
  }
  Ok({ sections, complete, needs_rebuild, })
}

///|
/// Host-only effective sections, owned by the system-prompt service.
/// Source: `projection.ts:67-73` `sectionAdmissionsDefinition`.
pub fn section_admissions_definition() -> @session_projection.ProjectionDefinition {
  {
    key: system_sections_key,
    state_schema: fn(value) {
      match section_admissions_from_json(value) {
        Ok(_) => Ok(())
        Err(message) => Err(message)
      }
    },
    init: fn(_header, _inherited) {
      section_admissions_to_json(empty_section_admissions())
    },
    apply: fn(state, event) {
      match section_admissions_from_json(state) {
        // The registry validates before a fold; an undecodable value here means
        // another writer replaced the cell's state shape, which this unit does
        // not interpret.
        Err(_) => state
        Ok(typed) =>
          match apply_section_admissions(typed, event) {
            None => state
            Some(next) => section_admissions_to_json(next)
          }
      }
    },
    wire: None,
    state_version: system_sections_state_version,
  }
}
