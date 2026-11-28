// System admissions built from captured contributions and committed state.
//
// Ported from deepseek-harness `packages/core/system-prompt/src/admission.ts`
// (194 lines: `RenderedSection`, `SystemAdmission`, `assertDistinctSections`,
// and `assembleSystemAdmission` with its append/build helpers).
//
// # Deviations from the TS source, all deliberate
//
// **`RenderedSection` is a closed enum.** TS writes the union as an
// intersection of a shared field block with an `active` or `retired` branch, so
// `replacement` exists only on the active arm. MoonBit names the two arms
// `RenderedActive` / `RenderedRetired`; the reader helpers keep the shared
// fields (`name`, `order`, `complete`) field-shaped.
//
// **`createMessage` needs an identity.** The TS mints a random UUID inside
// `createMessage`; the port carries `MessageId` as a caller-supplied brand
// (`llm/message.mbt`). One package-local counter mints
// `system-admission-<n>` ids, which keeps every admission write distinct
// within a process without inventing a UUID source this stage does not own.
//
// **`SystemMessage` is the port's `@llm.Message`.** The degraded system-message
// role of upstream landed as `Message` with `Role::System` and a
// `MessageSource::SystemPrompt` source (stage 2), so every construction here
// uses `@llm.create_message`.
//
// **Text trimming is the port's own scan.** Upstream relies on
// `String.prototype.trim` (ES WhiteSpace + LineTerminator). MoonBit's
// `String::trim` is ASCII-only, and `llm`'s `js_trim` is package-private, so
// `text.mbt` carries the same code-unit scan for this package.
//
// **`SystemAdmission` carries messages, not empty-friendly sums.** The TS arms
// are exactly `{kind:'append', messages}` and `{kind:'rebuild', message}`; the
// port keeps that shape as `Append(Array[Message])` / `Rebuild(Message)`.

///|
/// Captured instruction text, distinct from a source's retirement notice.
/// Source: `admission.ts:8-25` `RenderedSection`.
pub(all) enum RenderedSection {
  /// One committed-or-new source with its resolved text.
  RenderedActive(RenderedActiveSection)
  /// A disposition notice for a source that no longer has a live registration.
  RenderedRetired(RenderedRetiredSection)
}

///|
/// The `active` branch: one source's instructions for this assignment.
/// Source: `admission.ts:9-14`.
pub(all) struct RenderedActiveSection {
  /// Stable registration name.
  name : String
  /// Canonical placement, retained for history reconstruction.
  order : Double
  /// Trimmed instruction text; whitespace-only text withdraws instructions.
  text : String
  /// Optional producer notice placed before changed text.
  replacement : String?
  /// This contribution exclusively supersedes earlier sections.
  complete : Bool
}

///|
/// The `retired` branch: the notice a disposed source leaves behind.
/// Source: `admission.ts:15-21`.
pub(all) struct RenderedRetiredSection {
  /// The disposed source's name.
  name : String
  /// The disposed definition's canonical placement.
  order : Double
  /// Trimmed literal retirement notice.
  notice : String
  /// Whether the disposed definition was the complete prompt.
  complete : Bool
}

///|
/// One contribution's source name.
/// Source: `admission.ts:32` / `:34` — `.name`.
pub fn RenderedSection::name(self : RenderedSection) -> String {
  match self {
    RenderedActive(section) => section.name
    RenderedRetired(section) => section.name
  }
}

///|
/// Whether this contribution retires its source instead of admitting text.
pub fn RenderedSection::is_retired(self : RenderedSection) -> Bool {
  match self {
    RenderedActive(_) => false
    RenderedRetired(_) => true
  }
}

///|
/// Operation that brings committed state to the captured contributions.
/// Source: `admission.ts:27-30` `SystemAdmission`.
pub(all) enum SystemAdmission {
  /// Zero or more delta messages, appended in order.
  Append(Array[@llm.Message])
  /// One rebuilt system message replacing the effective prompt.
  Rebuild(@llm.Message)
}

///|
/// The mutable accumulation one message is built from — content blocks in
/// order, and the section records that point into them.
/// Source: `admission.ts:37-39` `MessageParts`.
priv struct MessageParts {
  content : Array[@llm.ContentBlock]
  sections : Array[@llm.SystemPromptSectionState]
}

///|
/// An empty accumulation.
/// Source: `admission.ts:41-43` `parts`.
fn message_parts() -> MessageParts {
  { content: [], sections: [], }
}

///|
/// The process-wide identity source for admission messages.
let admission_message_counter : Ref[Int] = { val: 0, }

///|
/// Mint one system-role message that the system-prompt producer owns.
/// Source: `admission.ts:139-143` — `createMessage({ role: 'system', content,
/// source: { kind: 'system-prompt', sections } })`.
fn admission_message(
  content : Array[@llm.ContentBlock],
  sections : Array[@llm.SystemPromptSectionState],
  reset? : Bool = false,
  complete? : Bool = false,
) -> @llm.Message {
  let id = admission_message_counter.val
  admission_message_counter.val = id + 1
  @llm.create_message(
    id=@llm.message_id("system-admission-\{id}"),
    role=@llm.System,
    content~,
    source=@llm.SystemPrompt(
      @llm.system_prompt_source(reset~, complete~, sections=Some(sections)),
    ),
  )
}

///|
/// Each contribution occupies one trimmed text block; adapters own separators.
/// Source: `admission.ts:45-50` `appendText`.
fn append_text(target : MessageParts, text : String) -> Int {
  let index = target.content.length()
  target.content.push(@llm.Text({ text: js_trim(text), }))
  index
}

///|
/// Append one active section record and, when present, its replacement notice.
/// Source: `admission.ts:52-65` `appendSection`.
fn append_section(
  target : MessageParts,
  section : RenderedActiveSection,
  notice? : String? = None,
) -> Unit {
  let notice_index : Array[Int]? = match notice {
    Some(text) =>
      if js_trim(text).length() > 0 {
        Some([append_text(target, text)])
      } else {
        None
      }
    None => None
  }
  target.sections.push(
    @llm.active_section(
      name=section.name,
      order=section.order.to_int(),
      content_index=append_text(target, section.text),
      notice_index~,
    ),
  )
}

///|
/// Append one retirement record with its notice as the section's only block.
/// Source: `admission.ts:67-73` `appendRetirement`.
fn append_retirement(
  target : MessageParts,
  section : RenderedRetiredSection,
) -> Unit {
  target.sections.push(
    @llm.retired_section(
      name=section.name,
      notice_index=Some([append_text(target, section.notice)]),
    ),
  )
}

///|
/// The supersession wording a whole-prompt replacement opens with.
/// Source: `admission.ts:75-80` `supersession`.
fn supersession(complete : Bool, has_instructions : Bool) -> String {
  if !has_instructions {
    "From this point onward, none of the earlier system-prompt sections apply."
  } else if complete {
    "From this point onward, the following complete system prompt replaces all earlier system-prompt sections."
  } else {
    "From this point onward, the following system-prompt sections replace all earlier system-prompt sections."
  }
}

///|
/// Reject contributions that cannot be attributed to one named source.
/// Source: `admission.ts:82-95` `assertDistinctSections`; the TS throws, the
/// port returns the same message.
pub fn assert_distinct_sections(
  sections : Array[RenderedSection],
) -> Result[Unit, String] {
  let names : Map[String, Unit] = Map([])
  for section in sections {
    let name = section.name()
    if name.length() == 0 {
      return Err("assembled prompt section name must be nonempty")
    }
    if names.contains(name) {
      return Err("duplicate assembled prompt section \"" + name + "\"")
    }
    names[name] = ()
  }
  Ok(())
}

///|
/// Compare captured source values with the committed state.
/// Source: `admission.ts:97-148` `assembleSystemAdmission`.
/// @param state - committed sections at the time of comparison.
/// @param sections - normalized, distinctly named contributions from one
///   assembly.
/// @returns append deltas or one rebuilt head; none once the same
///   contributions are committed.
pub fn assemble_system_admission(
  state : SectionAdmissions,
  sections : Array[RenderedSection],
) -> SystemAdmission {
  let previous : Map[String, CommittedSection] = Map([])
  for section in state.sections {
    previous[section.name] = section
  }
  // A retirement only matters when the committed state had admitted the name.
  let eligible : Array[RenderedSection] = []
  for section in sections {
    match section {
      RenderedActive(_) => eligible.push(section)
      RenderedRetired(retired) =>
        if previous.contains(retired.name) {
          eligible.push(RenderedRetired(retired))
        }
    }
  }
  let complete = sections.any(fn(section) {
    match section {
      RenderedActive(section) => section.complete
      RenderedRetired(section) => section.complete
    }
  })
  if state.needs_rebuild {
    return Rebuild(rebuild_system_prompt(previous, eligible, complete))
  }
  if complete != state.complete {
    return Append([replace_system_prompt(state, sections, eligible, complete)])
  }

  let updates : Array[RenderedSection] = []
  for section in eligible {
    match section {
      RenderedRetired(_) => updates.push(section)
      RenderedActive(active) =>
        match previous.get(active.name) {
          None =>
            if complete || active.text.length() > 0 {
              updates.push(RenderedActive(active))
            }
          Some(committed) =>
            if committed.text != active.text ||
              committed.order.to_double() != active.order {
              updates.push(RenderedActive(active))
            }
        }
    }
  }
  if updates.length() == 0 {
    return Append([])
  }
  if complete {
    return Append([replace_system_prompt(state, sections, updates, complete)])
  }

  let result = message_parts()
  for section in updates {
    match section {
      RenderedRetired(section) => append_retirement(result, section)
      RenderedActive(section) =>
        match previous.get(section.name) {
          None => append_section(result, section)
          Some(committed) =>
            if committed.text == section.text {
              // New sections and order-only updates need no notice.
              append_section(result, section)
            } else {
              let notice = match section.replacement {
                Some(replacement) => replacement
                None =>
                  if section.text.length() == 0 {
                    "The earlier instructions from " +
                    section.name +
                    " no longer apply."
                  } else {
                    "The following replaces the earlier instructions from " +
                    section.name +
                    "."
                  }
              }
              append_section(result, section, notice=Some(notice))
            }
        }
    }
  }
  Append([admission_message(result.content, result.sections)])
}

///|
/// A whole-prompt replacement uses the full presentation for its supersession
/// notice. The selected contributions supply its attributed blocks;
/// uncommitted retirements are already excluded.
/// Source: `admission.ts:155-184` `replaceSystemPrompt`.
fn replace_system_prompt(
  state : SectionAdmissions,
  presentation : Array[RenderedSection],
  contributions : Array[RenderedSection],
  complete : Bool,
) -> @llm.Message {
  let result = message_parts()
  let has_instructions = presentation.any(fn(section) {
    match section {
      RenderedActive(section) => section.text.length() > 0
      RenderedRetired(_) => false
    }
  })
  if state.sections.length() > 0 {
    let _ = append_text(result, supersession(complete, has_instructions))
  }
  for section in contributions {
    match section {
      RenderedRetired(section) => append_retirement(result, section)
      RenderedActive(section) =>
        if complete || section.text.length() > 0 {
          append_section(result, section)
        }
    }
  }
  admission_message(result.content, result.sections, reset=true, complete~)
}

///|
/// Rebuild only effective instructions; prior notices disappear with the old
/// system nodes.
/// Source: `admission.ts:186-194` `rebuildSystemPrompt`.
fn rebuild_system_prompt(
  previous : Map[String, CommittedSection],
  eligible : Array[RenderedSection],
  complete : Bool,
) -> @llm.Message {
  let result = message_parts()
  for section in eligible {
    match section {
      RenderedRetired(_) => ()
      RenderedActive(section) =>
        if complete ||
          section.text.length() > 0 ||
          previous.contains(section.name) {
          append_section(result, section)
        }
    }
  }
  admission_message(result.content, result.sections, reset=true, complete~)
}
