// The durable `systemSections` projection: its state shape and version, the
// fold from `system/message` source metadata, and the pending-rebuild flag.
//
// Ported from deepseek-harness `packages/core/system-prompt/src/projection.ts`
// and the projection-facing halves of `tests/admission.spec.ts`. The typed
// state is a port seam (`SectionAdmissions` over the registry's JSON state);
// these cases pin the codec and the fold that seam carries.

///|
/// Append one `system/message` surface node.
fn append_system_message(
  session : @session.Session,
  message : @llm.Message,
) -> Unit {
  let _ = session.append(
    @session.SystemMessage({ turn: 1, step: 1, message, }),
    surface_op=@session.Append,
  ) catch {
    error => abort(error.message())
  }
}

///|
/// One attributed system message.
fn attributed_message(
  id : String,
  sections : Array[@llm.SystemPromptSectionState],
  content : Array[@llm.ContentBlock],
  reset? : Bool = false,
  complete? : Bool = false,
) -> @llm.Message {
  @llm.create_message(
    id=@llm.message_id(id),
    role=@llm.System,
    content~,
    source=@llm.SystemPrompt(
      @llm.system_prompt_source(reset~, complete~, sections=Some(sections)),
    ),
  )
}

///|
test "declares the host-only systemSections unit at stateVersion 4 (projection.ts:67-73)" {
  let definition = @system_prompt.section_admissions_definition()
  assert_eq(definition.key, "systemSections")
  assert_eq(definition.state_version, 4)
  assert_true(definition.wire is None)
}

///|
test "initializes an empty committed state (projection.ts:32-34)" {
  let definition = @system_prompt.section_admissions_definition()
  let session = admission_session("projection-init")
  let state = (definition.init)(session.header, session.inherited_event_count)
  let typed = expect_ok(@system_prompt.section_admissions_from_json(state))
  assert_eq(typed.sections.length(), 0)
  assert_false(typed.complete)
  assert_false(typed.needs_rebuild)
  // The producer's object shape: sections, complete, needsRebuild.
  match state {
    Json::Object(fields) => {
      assert_true(fields.contains("sections"))
      assert_eq(fields.get("complete"), Some(Json::boolean(false)))
      assert_eq(fields.get("needsRebuild"), Some(Json::boolean(false)))
    }
    _ => abort("the state must be an object")
  }
}

///|
test "merges active records, deletes retired ones, and tracks complete (projection.ts:41-65)" {
  let session = admission_session("projection-fold")
  append_system_message(
    session,
    attributed_message(
      "first",
      [
        @llm.active_section(name="a", order=1, content_index=0),
        @llm.active_section(name="b", order=2, content_index=1),
      ],
      [text_block("A."), text_block("B.")],
    ),
  )
  let state = folded_state(session)
  assert_eq(state.sections.map(fn(section) { section.name }), ["a", "b"])
  assert_eq(state.sections[0].order, 1)
  assert_eq(state.sections[0].text, "A.")
  assert_false(state.complete)
  assert_false(state.needs_rebuild)

  append_system_message(
    session,
    attributed_message(
      "retire-a",
      [@llm.retired_section(name="a", notice_index=Some([0]))],
      [text_block("A retired.")],
      complete=true,
    ),
  )
  let retired = folded_state(session)
  assert_eq(retired.sections.map(fn(section) { section.name }), ["b"])
  assert_true(retired.complete)

  // A new `a` is appended after `b`, because the name had left the table.
  append_system_message(
    session,
    attributed_message(
      "new-a",
      [@llm.active_section(name="a", order=5, content_index=0)],
      [text_block("A again.")],
    ),
  )
  let reentered = folded_state(session)
  assert_eq(reentered.sections.map(fn(section) { section.name }), ["b", "a"])
  assert_eq(reentered.sections[1].order, 5)
  assert_eq(reentered.sections[1].text, "A again.")
  assert_false(reentered.complete)
}

///|
test "a reset replaces every earlier source (projection.ts:55-63)" {
  let session = admission_session("projection-reset")
  append_system_message(
    session,
    attributed_message(
      "before",
      [@llm.active_section(name="a", order=1, content_index=0)],
      [text_block("A.")],
    ),
  )
  append_system_message(
    session,
    attributed_message(
      "reset",
      [@llm.active_section(name="b", order=1, content_index=0)],
      [text_block("B.")],
      reset=true,
      complete=true,
    ),
  )
  let state = folded_state(session)
  assert_eq(state.sections.map(fn(section) { section.name }), ["b"])
  assert_true(state.complete)
}

///|
test "a system message without sections clears state and needs a rebuild (projection.ts:52-54)" {
  let session = admission_session("projection-legacy")
  append_system_message(
    session,
    attributed_message(
      "before",
      [@llm.active_section(name="a", order=1, content_index=0)],
      [text_block("A.")],
    ),
  )
  let legacy = @llm.create_message(
    id=@llm.message_id("legacy-projection"),
    role=@llm.System,
    content=[text_block("Whole prompt.")],
    source=@llm.SystemPrompt(@llm.system_prompt_source()),
  )
  append_system_message(session, legacy)
  let state = folded_state(session)
  assert_eq(state.sections.length(), 0)
  assert_false(state.complete)
  assert_true(state.needs_rebuild)
}

///|
test "compaction marks a rebuild and only a reset clears it (projection.ts:43-47, :63)" {
  let session = admission_session("projection-compaction")
  assert_false(needs_rebuild(session))
  mark_compaction(session)
  assert_true(needs_rebuild(session))
  // A non-reset admission keeps the pending rebuild.
  append_system_message(
    session,
    attributed_message(
      "during",
      [@llm.active_section(name="a", order=1, content_index=0)],
      [text_block("During.")],
    ),
  )
  let pending = folded_state(session)
  assert_true(pending.needs_rebuild)
  assert_eq(pending.sections.map(fn(section) { section.name }), ["a"])
  // The reset that ends a rebuild settles it.
  append_system_message(
    session,
    attributed_message(
      "rebuilt",
      [@llm.active_section(name="a", order=1, content_index=0)],
      [text_block("After.")],
      reset=true,
    ),
  )
  let settled = folded_state(session)
  assert_false(settled.needs_rebuild)
  assert_eq(settled.sections[0].text, "After.")
}

///|
test "an empty non-reset admission leaves the state value untouched (projection.ts:55)" {
  let definition = @system_prompt.section_admissions_definition()
  let session = admission_session("projection-noop")
  let initial = (definition.init)(session.header, session.inherited_event_count)
  let before = session.snapshot_events().length()
  append_system_message(session, attributed_message("empty", [], []))
  let events = session.snapshot_events()
  let mut state = initial
  for index in before..<events.length() {
    state = (definition.apply)(state, events[index])
  }
  assert_true(physical_equal(state, initial))
}

///|
test "rejects a persisted state the producer could not have written (projection.ts:24-28)" {
  assert_true(
    @system_prompt.section_admissions_from_json(Json::string("state")) is Err(_),
  )
  let missing = Json::object({
    "sections": Json::array([]),
    "complete": Json::boolean(false),
  })
  assert_true(@system_prompt.section_admissions_from_json(missing) is Err(_))
  let wrong_order = Json::object({
    "sections": Json::array([
      Json::object({
        "name": Json::string("a"),
        "order": Json::string("first"),
        "text": Json::string("A."),
      }),
    ]),
    "complete": Json::boolean(false),
    "needsRebuild": Json::boolean(false),
  })
  assert_true(
    @system_prompt.section_admissions_from_json(wrong_order) is Err(_),
  )
  let definition = @system_prompt.section_admissions_definition()
  assert_true((definition.state_schema)(missing) is Err(_))
  let valid = Json::object({
    "sections": Json::array([
      Json::object({
        "name": Json::string("a"),
        "order": Json::number(2.0),
        "text": Json::string("A."),
      }),
    ]),
    "complete": Json::boolean(true),
    "needsRebuild": Json::boolean(false),
  })
  assert_true((definition.state_schema)(valid) is Ok(_))
  let typed = expect_ok(@system_prompt.section_admissions_from_json(valid))
  assert_eq(typed.sections[0].name, "a")
  assert_eq(typed.sections[0].order, 2)
  assert_true(typed.complete)
}

///|
test "checkpoints the admitted sections at stateVersion 4 (admission.spec.ts:831)" {
  let h = admission_case()
  let session = admission_session("projection-checkpoint")
  let _ = h.prompt.section(registered("policy", 1.0, "Policy."))
  assert_eq(commit(h.prompt, session), ["Policy."])
  let checkpoint = h.projections.checkpoint(session) catch {
    error => abort(error.message())
  }
  let row = match checkpoint.get("systemSections") {
    Some(row) => row
    None => abort("expected a systemSections checkpoint row")
  }
  assert_eq(row.ver, 4)
  let state = expect_ok(@system_prompt.section_admissions_from_json(row.val))
  assert_eq(state.sections.map(fn(section) { section.name }), ["policy"])
  assert_eq(state.sections[0].text, "Policy.")
  assert_false(state.needs_rebuild)
}
