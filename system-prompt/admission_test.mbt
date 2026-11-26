// Section admission: rendered active/retired records, the append deltas and
// rebuilt heads they produce, and how a Session's committed `systemSections`
// state drives the next write.
//
// Ported from deepseek-harness
// `packages/core/system-prompt/tests/admission.spec.ts` (1093 lines). Each case
// names the upstream one it maps; the port's synchronous assemble and explicit
// projection attachment replace the spec's async plugin lifecycle, and cases
// that need a real tool-result surface or the projection checkpoint cache are
// recorded in the stage delivery notes instead of being restated here.

///|
/// The services one admission case drives: the registry, the projection
/// registry registered on the same context, and the prompt with the
/// `systemSections` unit attached.
struct AdmissionCase {
  ctx : @cordis.Context[TestService]
  prompt : @system_prompt.SystemPrompt[TestService]
  projections : @session_projection.SessionProjectionRegistry[TestService]
}

///|
/// Mount the admission harness.
/// Source: `admission.spec.ts:31-40` `harness`.
fn admission_case() -> AdmissionCase {
  let ctx : @cordis.Context[TestService] = @cordis.Context::new()
  let prompt = expect_ok(
    @system_prompt.SystemPrompt::new(ctx, config={
      ..@system_prompt.PromptConfig::new(),
      include_harness_identity: false,
    }),
  )
  let _ = prompt.register(fn(prompt) { Prompt(prompt) })
  let projections = @session_projection.SessionProjectionRegistry::new(
    ctx,
    @session.SessionStore::new(),
  )
  let _ = expect_ok(prompt.register_admission(projections))
  { ctx, prompt, projections, }
}

///|
/// One detached Session seeded with an open turn and step, as the upstream
/// harness does before its first commit.
/// Source: `admission.spec.ts:36-38`.
fn admission_session(id : String) -> @session.Session {
  let session = @session.Session::create(@session.session_id(id)) catch {
    error => abort(error.message())
  }
  let _ = session.append(@session.TurnStart({ turn: 1, })) catch {
    error => abort(error.message())
  }
  let _ = session.append(@session.StepStart({ turn: 1, step: 1, })) catch {
    error => abort(error.message())
  }
  session
}

///|
/// Assemble with one Session receiving the captured sections.
/// Source: `admission.spec.ts:38` — `assemble({ ...context, session })`.
fn assemble_for(
  prompt : @system_prompt.SystemPrompt[TestService],
  session : @session.Session,
  scope? : @scope.ScopeKey,
) -> @system_prompt.PromptAssembly {
  let context = match scope {
    Some(scope) =>
      @system_prompt.AssembleContext::for_scope(scope).with_session(session)
    None => @system_prompt.AssembleContext::none().with_session(session)
  }
  expect_ok(prompt.assemble(context~))
}

///|
/// The writes one assembly would admit now.
fn admission_updates(
  assembly : @system_prompt.PromptAssembly,
  retry? : Bool = false,
) -> Array[@system_prompt.SystemUpdate] {
  match (assembly.system_updates)(retry) {
    Ok(updates) => updates
    Err(message) => abort(message)
  }
}

///|
/// The messages an assembly would admit now, excluding the cleanup writes that
/// precede a rebuilt head.
/// Source: `admission.spec.ts:1086-1091` `admittedMessages`.
fn admitted_messages(
  assembly : @system_prompt.PromptAssembly,
) -> Array[@llm.Message] {
  let messages : Array[@llm.Message] = []
  for update in admission_updates(assembly) {
    let appends = match update.op {
      @session.Append => true
      @session.Replace(_, _) => false
    }
    let reset = match update.message.source {
      @llm.SystemPrompt(source) => source.reset
      _ => false
    }
    if appends || reset {
      messages.push(update.message)
    }
  }
  messages
}

///|
/// The model-facing text of one message: its text blocks, joined as the
/// upstream helper joins them.
/// Source: `admission.spec.ts:38-40`.
fn admitted_text(message : @llm.Message) -> String {
  let texts : Array[String] = []
  for block in message.content {
    match block {
      @llm.Text(block) => if block.text.length() > 0 { texts.push(block.text) }
      _ => ()
    }
  }
  texts.join("\n\n")
}

///|
/// Append every write one assembly admits, in order.
/// Source: `admission.spec.ts:60-64` `admit`.
fn admit(
  session : @session.Session,
  assembly : @system_prompt.PromptAssembly,
) -> Unit {
  for update in admission_updates(assembly) {
    match update.source_event_seqs {
      Some(seqs) => {
        let _ = session.append(
          @session.SystemMessage({ turn: 1, step: 1, message: update.message, }),
          surface_op=update.op,
          source_event_seqs=seqs,
        ) catch {
          error => abort(error.message())
        }
      }
      None => {
        let _ = session.append(
          @session.SystemMessage({ turn: 1, step: 1, message: update.message, }),
          surface_op=update.op,
        ) catch {
          error => abort(error.message())
        }
      }
    }
  }
}

///|
/// Commit one fresh assembly and return the text each admitted message carries.
/// Source: `admission.spec.ts:38-44` `commit`.
fn commit(
  prompt : @system_prompt.SystemPrompt[TestService],
  session : @session.Session,
  scope? : @scope.ScopeKey,
) -> Array[String] {
  let assembly = assemble_for(prompt, session, scope?)
  let texts : Array[String] = []
  for message in admitted_messages(assembly) {
    texts.push(admitted_text(message))
  }
  admit(session, assembly)
  texts
}

///|
/// Commit one already-captured assembly.
/// Source: `admission.spec.ts:38-44` `commit(target, context, accepted)`.
fn commit_captured(
  session : @session.Session,
  assembly : @system_prompt.PromptAssembly,
) -> Array[String] {
  let texts : Array[String] = []
  for message in admitted_messages(assembly) {
    texts.push(admitted_text(message))
  }
  admit(session, assembly)
  texts
}

///|
/// The section records one admitted message carries.
fn message_sections(
  message : @llm.Message,
) -> Array[@llm.SystemPromptSectionState] {
  match message.source {
    @llm.SystemPrompt(source) => source.sections.unwrap_or([])
    _ => []
  }
}

///|
/// One text block.
fn text_block(text : String) -> @llm.ContentBlock {
  @llm.Text({ text, })
}

///|
/// The `systemSections` state folded from one Session's log.
/// Source: `admission.spec.ts:66-71` `needsRebuild` — the same `init`/`apply`
/// fold, decoded into the port's typed state.
fn folded_state(session : @session.Session) -> @system_prompt.SectionAdmissions {
  let definition = @system_prompt.section_admissions_definition()
  let mut state = (definition.init)(
    session.header,
    session.inherited_event_count,
  )
  for event in session.snapshot_events() {
    state = (definition.apply)(state, event)
  }
  expect_ok(@system_prompt.section_admissions_from_json(state))
}

///|
/// Whether this Session's committed state still needs a full rebuild.
fn needs_rebuild(session : @session.Session) -> Bool {
  folded_state(session).needs_rebuild
}

///|
/// Mark a compaction summary without replacing any surface node.
/// Source: `admission.spec.ts:73-76` `markCompaction`.
fn mark_compaction(session : @session.Session) -> Unit {
  let _ = session.append(
    @session.Extension("compaction/summary", Json::object({})),
  ) catch {
    error => abort(error.message())
  }
}

///|
/// The canonical (name, order, text) view of the active records in a message.
/// Source: `admission.spec.ts:46-50` `canonical`.
fn canonical(message : @llm.Message) -> Array[(String, Int, String)] {
  let view : Array[(String, Int, String)] = []
  for section in message_sections(message) {
    match section.state {
      @llm.Active(order, content_index) => {
        let text = match message.content.get(content_index) {
          Some(@llm.Text(block)) => block.text
          _ => ""
        }
        view.push((section.name, order, text))
      }
      @llm.Retired => ()
    }
  }
  view
}

///|
/// A static section with an optional replacement notice and retirement text.
fn registered(
  name : String,
  order : Double,
  text : String,
  replacement? : String? = None,
  retirement? : String? = None,
  complete? : Bool = false,
) -> @system_prompt.PromptSection {
  @system_prompt.PromptSection::new(
    name,
    order,
    @system_prompt.PromptText::Static(text),
    replacement~,
    retirement~,
    complete~,
  )
}

///|
test "introduces sections in order and sends only changed rendered text (admission.spec.ts:125)" {
  let h = admission_case()
  let session = admission_session("sections")
  let directory : Ref[String] = { val: "/first", }
  let _ = h.prompt.variable("directory", fn(_context) { Some(directory.val) })
  let _ = h.prompt.section(registered("stable", 1.0, "Stable instructions."))
  let _ = h.prompt.section(
    registered(
      "directory",
      2.0,
      "Directory: {{directory}}",
      replacement=Some("The directory has changed."),
    ),
  )
  let prepared = assemble_for(h.prompt, session)
  let prepared_messages = admitted_messages(prepared)
  assert_eq(prepared_messages[0].content, [
    text_block("Stable instructions."),
    text_block("Directory: /first"),
  ])
  assert_eq(message_sections(prepared_messages[0]), [
    @llm.active_section(name="stable", order=1, content_index=0),
    @llm.active_section(name="directory", order=2, content_index=1),
  ])
  assert_eq(commit(h.prompt, session), [
    "Stable instructions.\n\nDirectory: /first",
  ])
  assert_eq(commit(h.prompt, session), [])
  directory.val = "/second"
  let changed = assemble_for(h.prompt, session)
  let changed_messages = admitted_messages(changed)
  assert_eq(changed_messages[0].content, [
    text_block("The directory has changed."),
    text_block("Directory: /second"),
  ])
  assert_eq(message_sections(changed_messages[0]), [
    @llm.active_section(
      name="directory",
      order=2,
      content_index=1,
      notice_index=Some([0]),
    ),
  ])
  assert_eq(commit_captured(session, changed), [
    "The directory has changed.\n\nDirectory: /second",
  ])
  assert_eq(commit(h.prompt, session), [])
}

///|
test "attributes each source notice without including it in effective instructions (admission.spec.ts:155)" {
  let h = admission_case()
  let session = admission_session("notices")
  let first : Ref[String] = { val: "First.", }
  let second : Ref[String] = { val: "Second.", }
  let dispose_first = expect_ok(
    h.prompt.section(
      @system_prompt.PromptSection::new(
        "first",
        1.0,
        @system_prompt.PromptText::Dynamic(fn(_context) { first.val }),
        replacement=Some("First changed."),
        retirement=Some("First retired."),
      ),
    ),
  )
  let dispose_second = expect_ok(
    h.prompt.section(
      @system_prompt.PromptSection::new(
        "second",
        2.0,
        @system_prompt.PromptText::Dynamic(fn(_context) { second.val }),
        replacement=Some("Second changed."),
        retirement=Some("Second retired."),
      ),
    ),
  )
  assert_eq(commit(h.prompt, session), ["First.\n\nSecond."])
  first.val = "Updated first."
  second.val = ""
  let changed = assemble_for(h.prompt, session)
  let changed_message = admitted_messages(changed)[0]
  assert_eq(changed_message.content, [
    text_block("First changed."),
    text_block("Updated first."),
    text_block("Second changed."),
    text_block(""),
  ])
  assert_eq(message_sections(changed_message), [
    @llm.active_section(
      name="first",
      order=1,
      content_index=1,
      notice_index=Some([0]),
    ),
    @llm.active_section(
      name="second",
      order=2,
      content_index=3,
      notice_index=Some([2]),
    ),
  ])
  admit(session, changed)
  // A compacted copy rebuilds effective instructions only: every notice and
  // withdrawn text disappears with the old nodes.
  let compacted = rebuild_candidate(h, session, "notices-compacted")
  assert_eq(compacted.content, [text_block("Updated first."), text_block("")])
  assert_eq(canonical(compacted), [
    ("first", 1, "Updated first."),
    ("second", 2, ""),
  ])
  dispose_first()
  dispose_second()
  let retired = assemble_for(h.prompt, session)
  let retired_message = admitted_messages(retired)[0]
  assert_eq(retired_message.content, [
    text_block("First retired."),
    text_block("Second retired."),
  ])
  assert_eq(message_sections(retired_message), [
    @llm.retired_section(name="first", notice_index=Some([0])),
    @llm.retired_section(name="second", notice_index=Some([1])),
  ])
  assert_eq(commit_captured(session, retired), [
    "First retired.\n\nSecond retired.",
  ])
  assert_eq(rebuild_candidate(h, session, "notices-compacted-again").content, [])
  assert_eq(commit(h.prompt, session), [])
}

///|
test "trims literal sections and notices and omits new whitespace-only sections (admission.spec.ts:214)" {
  let h = admission_case()
  let session = admission_session("trim")
  let text : Ref[String] = { val: " \n{{literal}}\t ", }
  let blank : Ref[String] = { val: "\n", }
  let _ = h.prompt.section(
    @system_prompt.PromptSection::new(
      "blank",
      0.0,
      @system_prompt.PromptText::Dynamic(fn(_context) { blank.val }),
    ),
  )
  let leave = expect_ok(
    h.prompt.section(
      @system_prompt.PromptSection::new(
        "literal",
        1.0,
        @system_prompt.PromptText::Dynamic(fn(_context) { text.val }),
        interpolate=false,
        replacement=Some(" \nUpdated.\t "),
        retirement=Some(" \nRetired.\t "),
      ),
    ),
  )
  assert_eq(commit(h.prompt, session), ["{{literal}}"])
  let before_blank_change = session.snapshot_events()
  blank.val = "\n\n"
  assert_eq(commit(h.prompt, session), [])
  // A whitespace-only change is no change: nothing was written to the log.
  assert_eq(session.snapshot_events(), before_blank_change)
  text.val = " changed "
  assert_eq(commit(h.prompt, session), ["Updated.\n\nchanged"])
  leave()
  assert_eq(commit(h.prompt, session), ["Retired."])
}

///|
test "does not advance admission when a prepared update is not committed (admission.spec.ts:234)" {
  let h = admission_case()
  let session = admission_session("discarded")
  let _ = h.prompt.section(registered("policy", 1.0, "Policy."))
  let assembly = assemble_for(h.prompt, session)
  assert_eq(admitted_messages(assembly).length(), 1)
  // Reassembling before the first write still prepares the same first write.
  assert_eq(admitted_messages(assemble_for(h.prompt, session)).length(), 1)
  assert_eq(commit_captured(session, assembly), ["Policy."])
  assert_eq(admitted_messages(assembly).length(), 0)
  assert_eq(commit(h.prompt, session), [])
}

///|
test "retires through producer disposal without calling its text callback again (admission.spec.ts:245)" {
  let h = admission_case()
  let session = admission_session("disposed")
  let calls : Ref[Int] = { val: 0, }
  let dispose = expect_ok(
    h.prompt.section(
      @system_prompt.PromptSection::new(
        "plugin",
        1.0,
        @system_prompt.PromptText::Dynamic(fn(_context) {
          calls.val = calls.val + 1
          "Plugin instructions."
        }),
        retirement=Some("Plugin instructions no longer apply."),
      ),
    ),
  )
  assert_eq(commit(h.prompt, session), ["Plugin instructions."])
  assert_eq(calls.val, 1)
  dispose()
  assert_eq(commit(h.prompt, session), ["Plugin instructions no longer apply."])
  // The disposed definition is never evaluated again.
  assert_eq(calls.val, 1)
  assert_eq(commit(h.prompt, session), [])
}

///|
test "admits blank text updates and retires once when disposed (admission.spec.ts:296)" {
  let h = admission_case()
  let session = admission_session("blank")
  let text : Ref[String] = { val: "Current instructions.", }
  let release = expect_ok(
    h.prompt.section(
      @system_prompt.PromptSection::new(
        "plugin",
        1.0,
        @system_prompt.PromptText::Dynamic(fn(_context) { text.val }),
      ),
    ),
  )
  assert_eq(commit(h.prompt, session), ["Current instructions."])
  text.val = " "
  assert_eq(commit(h.prompt, session), [
    "The earlier instructions from plugin no longer apply.",
  ])
  let after_retraction = session.snapshot_events()
  text.val = "\n\n"
  assert_eq(commit(h.prompt, session), [])
  assert_eq(session.snapshot_events(), after_retraction)
  text.val = "Live again."
  // The upstream case does not assert this write; the live text replaces the
  // withdrawn instructions as an ordinary update.
  let _ = commit(h.prompt, session)
  release()
  release()
  assert_eq(commit(h.prompt, session), [
    "The earlier instructions from plugin no longer apply.",
  ])
  assert_eq(commit(h.prompt, session), [])
}

///|
test "compares inherited admissions independently with complete=false (admission.spec.ts:344)" {
  let h = admission_case()
  let parent = admission_session("inherited-parent-plain")
  let text : Ref[String] = { val: "Before.", }
  let _ = h.prompt.section(
    @system_prompt.PromptSection::new(
      "policy",
      1.0,
      @system_prompt.PromptText::Dynamic(fn(_context) { text.val }),
    ),
  )
  assert_eq(commit(h.prompt, parent), ["Before."])
  let child = @session.Session::create(
    @session.session_id("inherited-child-plain"),
    seed=parent.snapshot_events(),
  ) catch {
    error => abort(error.message())
  }
  assert_eq(commit(h.prompt, child), [])
  text.val = "After."
  assert_eq(commit(h.prompt, child), [
    "The following replaces the earlier instructions from policy.\n\nAfter.",
  ])
  assert_eq(commit(h.prompt, parent), [
    "The following replaces the earlier instructions from policy.\n\nAfter.",
  ])
}

///|
test "compares inherited admissions independently with complete=true (admission.spec.ts:344)" {
  let h = admission_case()
  let parent = admission_session("inherited-parent-complete")
  let text : Ref[String] = { val: "Before.", }
  let _ = h.prompt.section(
    @system_prompt.PromptSection::new(
      "policy",
      1.0,
      @system_prompt.PromptText::Dynamic(fn(_context) { text.val }),
      complete=true,
    ),
  )
  assert_eq(commit(h.prompt, parent), ["Before."])
  let child = @session.Session::create(
    @session.session_id("inherited-child-complete"),
    seed=parent.snapshot_events(),
  ) catch {
    error => abort(error.message())
  }
  assert_eq(commit(h.prompt, child), [])
  text.val = "After."
  let notice = "From this point onward, the following complete system prompt replaces all earlier system-prompt sections."
  assert_eq(commit(h.prompt, child), [notice + "\n\nAfter."])
}

///|
test "shares one source definition across Sessions without sharing retirement progress (admission.spec.ts:331)" {
  let h = admission_case()
  let first = admission_session("shared-first")
  let release = expect_ok(
    h.prompt.section(registered("shared", 1.0, "Shared.")),
  )
  assert_eq(commit(h.prompt, first), ["Shared."])
  let second = @session.Session::create(
    @session.session_id("shared-second"),
    seed=first.snapshot_events(),
  ) catch {
    error => abort(error.message())
  }
  assert_eq(commit(h.prompt, second), [])
  release()
  assert_eq(commit(h.prompt, first), [
    "The earlier instructions from shared no longer apply.",
  ])
  assert_eq(commit(h.prompt, first), [])
  assert_eq(commit(h.prompt, second), [
    "The earlier instructions from shared no longer apply.",
  ])
  assert_eq(commit(h.prompt, second), [])
}

///|
test "keeps scoped retirements out of other scopes (admission.spec.ts:442)" {
  let h = admission_case()
  let session = admission_session("scoped-retirement")
  let scope = mint_scope(h.ctx)
  let scoped_prompt = prompt_of(scope.ctx())
  let _ = scoped_prompt.section(
    registered(
      "persona",
      1.0,
      "Child persona.",
      retirement=Some("Child persona retired."),
    ),
  )
  assert_eq(commit(h.prompt, session, scope=scope_key(scope)), [
    "Child persona.",
  ])
  let other = admission_session("scoped-other")
  // The first commitment reserves an empty head even without instructions.
  assert_eq(commit(h.prompt, other), [""])
  scope.dispose()
  assert_eq(commit(h.prompt, other), [])
  assert_eq(commit(h.prompt, session, scope=scope_key(scope)), [
    "Child persona retired.",
  ])
  assert_eq(commit(h.prompt, session, scope=scope_key(scope)), [])
}

///|
test "keeps an accepted assembly stable when its registration is disposed before admission (admission.spec.ts:459)" {
  let h = admission_case()
  let session = admission_session("accepted")
  let release = expect_ok(
    h.prompt.section(registered("policy", 1.0, "Accepted instructions.")),
  )
  let accepted = assemble_for(h.prompt, session)
  release()
  assert_eq(commit_captured(session, accepted), ["Accepted instructions."])
  assert_eq(admitted_messages(accepted).length(), 0)
  assert_eq(commit(h.prompt, session), [
    "The earlier instructions from policy no longer apply.",
  ])
}

///|
test "rebuilds from uncommitted live text and clears newer suffix admissions (admission.spec.ts:469)" {
  let h = admission_case()
  let session = admission_session("rebuild")
  let text : Ref[String] = { val: "Before.", }
  let _ = h.prompt.section(registered("stable", 0.0, "Stable."))
  let _ = h.prompt.section(
    @system_prompt.PromptSection::new(
      "policy",
      1.0,
      @system_prompt.PromptText::Dynamic(fn(_context) { text.val }),
    ),
  )
  assert_eq(commit(h.prompt, session), ["Stable.\n\nBefore."])
  text.val = "During."
  assert_eq(commit(h.prompt, session), [
    "The following replaces the earlier instructions from policy.\n\nDuring.",
  ])
  text.val = "After."
  assert_eq(commit(h.prompt, session), [
    "The following replaces the earlier instructions from policy.\n\nAfter.",
  ])
  text.val = "Latest, uncommitted."
  mark_compaction(session)
  assert_true(needs_rebuild(session))
  let assembly = assemble_for(h.prompt, session)
  let admitted = admitted_messages(assembly)
  assert_eq(admitted.length(), 1)
  assert_eq(canonical(admitted[0]), [
    ("stable", 0, "Stable."),
    ("policy", 1, "Latest, uncommitted."),
  ])
  assert_eq(admitted_text(admitted[0]), "Stable.\n\nLatest, uncommitted.")
  assert_eq(commit_captured(session, assembly), [
    "Stable.\n\nLatest, uncommitted.",
  ])
  assert_false(needs_rebuild(session))
  assert_eq(commit(h.prompt, session), [])
}

///|
test "rebuilds the head over a legacy whole prompt without sections (admission.spec.ts:533)" {
  let h = admission_case()
  let session = admission_session("legacy")
  let legacy = @llm.create_message(
    id=@llm.message_id("legacy"),
    role=@llm.System,
    content=[text_block("Legacy instructions.")],
    source=@llm.SystemPrompt(@llm.system_prompt_source()),
  )
  let head = session.append(
    @session.SystemMessage({ turn: 1, step: 1, message: legacy, }),
    surface_op=@session.Append,
  ) catch {
    error => abort(error.message())
  }
  let _ = session.append(
    @session.UserMessage(
      @llm.create_message(
        id=@llm.message_id("earlier-task"),
        role=@llm.User,
        content=[text_block("Earlier task.")],
        source=@llm.User,
      ),
    ),
    surface_op=@session.Append,
  ) catch {
    error => abort(error.message())
  }
  assert_true(needs_rebuild(session))
  let _ = h.prompt.section(registered("current", 1.0, "Current instructions."))
  assert_eq(commit(h.prompt, session), ["Current instructions."])
  let last = session.snapshot_events()[session.snapshot_events().length() - 1]
  assert_eq(last.surface_op, Some(@session.Replace(head.seq, head.seq)))
  assert_eq(last.source_event_seqs, Some([head.seq]))
  assert_false(needs_rebuild(session))
  assert_eq(commit(h.prompt, session), [])
}

///|
test "rebuilds an empty head over a legacy whole prompt when no sections are registered (admission.spec.ts:533)" {
  let h = admission_case()
  let session = admission_session("legacy-empty")
  let legacy = @llm.create_message(
    id=@llm.message_id("legacy-empty"),
    role=@llm.System,
    content=[text_block("Legacy instructions.")],
    source=@llm.SystemPrompt(@llm.system_prompt_source()),
  )
  let _ = session.append(
    @session.SystemMessage({ turn: 1, step: 1, message: legacy, }),
    surface_op=@session.Append,
  ) catch {
    error => abort(error.message())
  }
  assert_eq(commit(h.prompt, session), [""])
  assert_false(needs_rebuild(session))
  assert_eq(commit(h.prompt, session), [])
}

///|
test "preserves intervening history through complete-prompt entry and exit (admission.spec.ts:543)" {
  let h = admission_case()
  let session = admission_session("complete-exit")
  let _ = h.prompt.section(registered("normal", 1.0, "Ordinary instructions."))
  assert_eq(commit(h.prompt, session), ["Ordinary instructions."])
  let _ = session.append(
    @session.UserMessage(
      @llm.create_message(
        id=@llm.message_id("ordinary-task"),
        role=@llm.User,
        content=[text_block("Ordinary task.")],
        source=@llm.User,
      ),
    ),
    surface_op=@session.Append,
  ) catch {
    error => abort(error.message())
  }
  let complete_notice = "From this point onward, the following complete system prompt replaces all earlier system-prompt sections."
  let entered = expect_ok(
    h.prompt.section(
      registered("exclusive", 2.0, "Exclusive instructions.", complete=true),
    ),
  )
  assert_eq(commit(h.prompt, session), [
    complete_notice + "\n\nExclusive instructions.",
  ])
  assert_eq(commit(h.prompt, session), [])
  entered()
  assert_eq(commit(h.prompt, session), [
    "From this point onward, the following system-prompt sections replace all earlier system-prompt sections.\n\nOrdinary instructions.\n\nThe earlier instructions from exclusive no longer apply.",
  ])
  assert_eq(commit(h.prompt, session), [])
}

///|
test "exits complete text into no active sections (admission.spec.ts:580)" {
  let h = admission_case()
  let session = admission_session("complete-empty")
  let leave = expect_ok(
    h.prompt.section(registered("exclusive", 1.0, "", complete=true)),
  )
  assert_eq(commit(h.prompt, session), [""])
  assert_eq(commit(h.prompt, session), [])
  leave()
  assert_eq(commit(h.prompt, session), [
    "From this point onward, none of the earlier system-prompt sections apply.\n\nThe earlier instructions from exclusive no longer apply.",
  ])
  assert_eq(commit(h.prompt, session), [])
}

///|
test "rejects blank custom retirement text before registering (admission.spec.ts:614)" {
  let h = admission_case()
  let session = admission_session("blank-retirement")
  let error = expect_err(
    h.prompt.section(
      registered("policy", 1.0, "Instructions.", retirement=Some(" \n\t ")),
    ),
  )
  assert_true(error.contains("nonempty literal"))
  let assembly = assemble_for(h.prompt, session)
  assert_false(assembly.sections.any(fn(section) { section.name == "policy" }))
}

///|
test "omits a retired source from a full rebuild and introduces it normally afterward (admission.spec.ts:638)" {
  let h = admission_case()
  let session = admission_session("rebuild-retired")
  let release = expect_ok(
    h.prompt.section(registered("policy", 1.0, "Before.")),
  )
  assert_eq(commit(h.prompt, session), ["Before."])
  release()
  assert_eq(commit(h.prompt, session), [
    "The earlier instructions from policy no longer apply.",
  ])
  // The pending rebuild drops notices, so the rebuilt prompt is empty.
  mark_compaction(session)
  let assembly = assemble_for(h.prompt, session)
  assert_eq(admitted_messages(assembly)[0].content, [])
  assert_eq(message_sections(admitted_messages(assembly)[0]), [])
  assert_eq(commit_captured(session, assembly), [""])
  assert_eq(commit(h.prompt, session), [])
  let _ = h.prompt.section(registered("policy", 1.0, "Before."))
  assert_eq(commit(h.prompt, session), ["Before."])
}

///|
test "omits an uncommitted retirement notice from a pending full rebuild (admission.spec.ts:1014)" {
  let h = admission_case()
  let session = admission_session("pending-retirement")
  let dispose = expect_ok(
    h.prompt.section(
      registered("policy", 1.0, "Before.", retirement=Some("Retired.")),
    ),
  )
  assert_eq(commit(h.prompt, session), ["Before."])
  dispose()
  mark_compaction(session)
  let assembly = assemble_for(h.prompt, session)
  assert_eq(admitted_messages(assembly)[0].content, [])
  assert_eq(message_sections(admitted_messages(assembly)[0]), [])
  assert_eq(commit_captured(session, assembly), [""])
  assert_eq(commit(h.prompt, session), [])
}

///|
test "returns only a pending rebuild for a retry (admission.spec.ts:935)" {
  let h = admission_case()
  let session = admission_session("retry")
  let _ = h.prompt.section(registered("policy", 1.0, "Instructions."))
  let assembly = assemble_for(h.prompt, session)
  assert_eq(admission_updates(assembly, retry=true).length(), 0)
  assert_eq(commit_captured(session, assembly), ["Instructions."])
  mark_compaction(session)
  let retry = admission_updates(assembly, retry=true)
  assert_eq(retry.length(), 1)
  match retry[0].message.source {
    @llm.SystemPrompt(source) => assert_true(source.reset)
    _ => abort("expected a system-prompt source")
  }
}

///|
test "settles a pending rebuild with the first canonical system message, even when empty (admission.spec.ts:964)" {
  let h = admission_case()
  let session = admission_session("settle-empty")
  mark_compaction(session)
  assert_true(needs_rebuild(session))
  assert_eq(commit(h.prompt, session), [""])
  assert_false(needs_rebuild(session))
  let mut first : @session.SessionEvent? = None
  for event in session.snapshot_events() {
    if first is None && event.event_type() == "system/message" {
      first = Some(event)
    }
  }
  match first {
    Some(event) =>
      match event.data {
        @session.SystemMessage(data) =>
          match data.message.source {
            @llm.SystemPrompt(source) => {
              assert_true(source.reset)
              assert_eq(source.sections, Some([]))
            }
            _ => abort("expected a system-prompt source")
          }
        _ => abort("expected a system message")
      }
    None => abort("expected a committed system message")
  }
  assert_eq(commit(h.prompt, session), [])
}

///|
test "recognizes an attributed empty head before admitting a complete prompt (admission.spec.ts:1027)" {
  let h = admission_case()
  let session = admission_session("empty-head")
  let empty = @llm.create_message(
    id=@llm.message_id("empty-head"),
    role=@llm.System,
    content=[],
    source=@llm.SystemPrompt(@llm.system_prompt_source(sections=Some([]))),
  )
  let _ = session.append(
    @session.SystemMessage({ turn: 1, step: 1, message: empty, }),
    surface_op=@session.Append,
  ) catch {
    error => abort(error.message())
  }
  assert_eq(commit(h.prompt, session), [])
  let _ = h.prompt.section(
    registered("complete", 1.0, "Complete instructions.", complete=true),
  )
  assert_eq(commit(h.prompt, session), ["Complete instructions."])
  assert_eq(commit(h.prompt, session), [])
}

///|
test "allows a text update without a replacement notice (admission.spec.ts:1038)" {
  let h = admission_case()
  let session = admission_session("no-notice")
  let text : Ref[String] = { val: "Before.", }
  let _ = h.prompt.section(
    @system_prompt.PromptSection::new(
      "policy",
      1.0,
      @system_prompt.PromptText::Dynamic(fn(_context) { text.val }),
      replacement=Some(""),
    ),
  )
  assert_eq(commit(h.prompt, session), ["Before."])
  text.val = "After."
  assert_eq(commit(h.prompt, session), ["After."])
}

///|
test "omits retirement of a source absent from committed state (admission.spec.ts:1047)" {
  let session = admission_session("no-admission")
  let state = folded_state(session)
  let admission = @system_prompt.assemble_system_admission(state, [
    @system_prompt.RenderedRetired({
      name: "uncommitted",
      order: 1.0,
      notice: "Retired.",
      complete: false,
    }),
  ])
  match admission {
    @system_prompt.Append(messages) => assert_eq(messages, [])
    @system_prompt.Rebuild(_) =>
      abort("an uncommitted retirement must not rebuild")
  }
}

///|
test "orders rebuilt sections by numeric order and then source name (admission.spec.ts:1055)" {
  let h = admission_case()
  let session = admission_session("rebuild-order")
  let _ = h.prompt.section(registered("z", 5.0, "z"))
  let _ = h.prompt.section(registered("early", 1.0, "early"))
  let _ = h.prompt.section(registered("a", 5.0, "a"))
  let _ = h.prompt.section(registered("m", 5.0, "m"))
  let message = admitted_messages(assemble_for(h.prompt, session))[0]
  let names : Array[String] = []
  for entry in canonical(message) {
    names.push(entry.0)
  }
  assert_eq(names, ["early", "a", "m", "z"])
  let compacted = rebuild_candidate(h, session, "rebuild-order-compacted")
  let rebuilt : Array[String] = []
  for entry in canonical(compacted) {
    rebuilt.push(entry.0)
  }
  assert_eq(rebuilt, ["early", "a", "m", "z"])
}

///|
/// The rebuilt head a compacted copy of `session` would produce.
/// Source: `admission.spec.ts:78-82` `rebuildCandidate`.
fn rebuild_candidate(
  h : AdmissionCase,
  session : @session.Session,
  id : String,
) -> @llm.Message {
  let copy = @session.Session::create(
    @session.session_id(id),
    seed=session.snapshot_events(),
  ) catch {
    error => abort(error.message())
  }
  mark_compaction(copy)
  admitted_messages(assemble_for(h.prompt, copy))[0]
}

///|
test "rejects ambiguous assembled identities before writing admission metadata (admission.spec.ts:669)" {
  let h = admission_case()
  let session = admission_session("ambiguous")
  let sections : Ref[Array[@system_prompt.AssembledSection]] = {
    val: [assembled("", "Invalid.")],
  }
  let _ = h.prompt.on_assemble(h.ctx, fn(_assembly, _context, next) {
    { ..next(), sections: sections.val, }
  })
  let error = match assemble_for_err(h.prompt, session) {
    Err(message) => message
    Ok(_) => abort("expected the assembly to fail")
  }
  assert_true(error.contains("name must be nonempty"))
  sections.val = [assembled("same", "First."), assembled("same", "Second.")]
  let duplicate = match assemble_for_err(h.prompt, session) {
    Err(message) => message
    Ok(_) => abort("expected the assembly to fail")
  }
  assert_true(duplicate.contains("duplicate assembled"))
}

///|
/// Assemble, keeping the failure message.
fn assemble_for_err(
  prompt : @system_prompt.SystemPrompt[TestService],
  session : @session.Session,
) -> Result[@system_prompt.PromptAssembly, String] {
  prompt.assemble(
    context=@system_prompt.AssembleContext::none().with_session(session),
  )
}
