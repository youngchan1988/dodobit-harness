// Durable runtime-context admission.
//
// Ported from deepseek-harness
// `packages/core/agent-loop/tests/runtime-context.spec.ts` (0.2.3-alpha.2;
// 150 lines). Each case names the spec assertion it mirrors.
//
// `system-prompt-projection.spec.ts` is not ported: `101f26de4e` deleted it
// together with `SystemPromptProjection`. Its behavior now belongs to
// `PromptAssembly::system_updates`, which `system-prompt/admission_test.mbt`
// and `agent-loop/system_prompt_admission_test.mbt` cover.
//
// # Harness differences
//
// The spec's `harness()` mounts a Cordis `Context` plus `SessionStore`; the
// port's session package owns its event feed directly, so a bare
// `SessionStore` is the whole fixture. Message identities are deterministic
// (`@llm.message_id`), standing in for the uuid the TS constructor minted.

///|
/// A store with no sessions yet — the spec's `harness()`.
fn prompt_store() -> @session.SessionStore {
  @session.SessionStore::new()
}

///|
/// The spec's `ctx.sessions.create(...)`.
fn create_session(
  store : @session.SessionStore,
  id : String,
) -> @session.Session raise @session.SessionError {
  store.create(id=@session.session_id(id))
}

///|
/// One named contribution. The spec's `sections(text)` uses the
/// `sandbox:policy` name throughout.
fn section_text(name : String, text : String) -> @llm.ContextSnapshotSection {
  { name, text, }
}

///|
/// The spec's `sections(text)`.
fn sections(text : String) -> Array[@llm.ContextSnapshotSection] {
  [section_text("sandbox:policy", text)]
}

///|
/// The spec's `contextMessage(text, contributions?)`. `contributions == None`
/// is the legacy source with no declared form; `Some([])` is an explicit
/// snapshot holding no contributions.
fn context_message(
  text : String,
  contributions : Array[@llm.ContextSnapshotSection]?,
) -> @llm.Message {
  let form : @llm.ContextForm = match contributions {
    Some(value) => @llm.Snapshot(value)
    None => @llm.Undeclared
  }
  @llm.create_user_message(
    id=@llm.message_id("context-\{text}"),
    content=[@llm.Text({ text, })],
    source=@llm.Named(@agent_loop.system_prompt_source, form),
  )
}

///|
/// Whether one seq survives on the session's surface.
fn surface_contains(
  session : @session.Session,
  seq : @session.SessionSeq,
) -> Bool {
  match session.surface().nodes() {
    Ok(nodes) => nodes.contains(seq)
    Err(_) => false
  }
}

///|
/// One surface append. Source: every `session.append(..., { surfaceOp:
/// 'append' })` in the spec.
fn append_user(
  session : @session.Session,
  message : @llm.Message,
) -> @session.SessionEvent raise @session.SessionError {
  session.append(@session.UserMessage(message), surface_op=@session.Append)
}

///|
/// Replace exactly one surface node, citing it — the spec's compaction
/// replace.
fn replace_at(
  session : @session.Session,
  seq : @session.SessionSeq,
  message : @llm.Message,
) -> @session.SessionEvent raise @session.SessionError {
  session.append(
    @session.UserMessage(message),
    surface_op=@session.Replace(seq, seq),
    source_event_seqs=[seq],
  )
}

///|
/// The text of a projected reminder.
fn reminder_text(message : @llm.Message) -> String {
  match message.content {
    [@llm.Text(block)] => block.text
    _ => abort("expected one text block")
  }
}

///|
/// The first snapshot's framing.
let initial_reminder : String = "<system-reminder>\nThe following information describes your current session:\n\nretained\n</system-reminder>"

///|
/// A replacement snapshot's framing.
let updated_reminder : String = "<system-reminder>\nThe following information describes your current session. It replaces earlier versions of this context, including any retained in conversation summaries.\n\nnext\n</system-reminder>"

///|
/// The cleared reminder.
let cleared_reminder : String = "<system-reminder>\nCurrent runtime context: none. Earlier runtime-context snapshots no longer apply.\n</system-reminder>"

///|
/// Source: `runtime-context.spec.ts:17` — "restores the latest visible owned
/// snapshot and ignores other sessions".
test "restores the latest visible owned snapshot and ignores other sessions (runtime-context.spec.ts:17)" {
  let store = prompt_store()
  let session = create_session(store, "runtime-context-replay")
  let retained = append_user(
    session,
    context_message(initial_reminder, Some(sections("retained"))),
  )
  let shadowed = append_user(session, context_message("shadowed", None))
  let _ = replace_at(session, shadowed.seq, user_message("summary"))

  let projection = @agent_loop.RuntimeContextProjection::new(store, session)
  assert_true(surface_contains(session, retained.seq))
  assert_true(projection.project(sections("retained")) is None)
  match projection.project(sections("next")) {
    Some(message) => {
      assert_eq(reminder_text(message), updated_reminder)
      assert_eq(
        message.source,
        @llm.Named(
          @agent_loop.system_prompt_source,
          @llm.Snapshot(sections("next")),
        ),
      )
    }
    None => abort("expected an updated reminder")
  }

  let other = create_session(store, "runtime-context-other")
  let _ = append_user(other, context_message("other", None))
  assert_true(projection.project(sections("retained")) is None)
}

///|
/// Source: `runtime-context.spec.ts:55` — "omits supersession until a snapshot
/// commits and deduplicates initial, updated, and cleared reminders".
test "omits supersession until a snapshot commits and deduplicates initial, updated, and cleared reminders (runtime-context.spec.ts:55)" {
  let store = prompt_store()
  let session = create_session(store, "runtime-context-dedupe")
  let projection = @agent_loop.RuntimeContextProjection::new(store, session)
  assert_true(projection.project([]) is None)
  let first = match projection.project(sections("retained")) {
    Some(message) => message
    None => abort("expected the first reminder")
  }
  assert_eq(reminder_text(first), initial_reminder)
  match projection.project(sections("retained")) {
    Some(message) => assert_eq(reminder_text(message), initial_reminder)
    None => abort("a proposal does not advance committed state")
  }
  let _ = append_user(session, first)
  assert_true(projection.project(sections("retained")) is None)

  let next = match projection.project(sections("next")) {
    Some(message) => message
    None => abort("expected an updated reminder")
  }
  assert_eq(reminder_text(next), updated_reminder)
  let _ = append_user(session, next)
  assert_true(projection.project(sections("next")) is None)
  // A restored projection sees the committed contributions too.
  assert_true(
    @agent_loop.RuntimeContextProjection::new(store, session).project(
      sections("next"),
    )
    is None,
  )

  let cleared = match projection.project([]) {
    Some(message) => message
    None => abort("expected the cleared reminder")
  }
  assert_eq(reminder_text(cleared), cleared_reminder)
  let _ = append_user(session, cleared)
  assert_true(projection.project([]) is None)
  // An empty committed snapshot still reports the next real contribution.
  match projection.project(sections("next")) {
    Some(message) => assert_eq(reminder_text(message), updated_reminder)
    None => abort("expected the restored update")
  }
}

///|
/// Source: `runtime-context.spec.ts:75` — "overrides context retained in
/// summaries after compaction (resume: %s)".
fn compaction_override(resumed : Bool) -> Unit raise {
  let store = prompt_store()
  let session = create_session(store, "runtime-context-compacted")
  let projection = @agent_loop.RuntimeContextProjection::new(store, session)
  let first = append_user(
    session,
    context_message(initial_reminder, Some(sections("retained"))),
  )
  let _ = replace_at(
    session,
    first.seq,
    user_message("Summary: the previous policy was retained."),
  )
  let active = if resumed {
    @agent_loop.RuntimeContextProjection::new(store, session)
  } else {
    projection
  }
  match active.project(sections("retained")) {
    Some(message) =>
      assert_eq(
        reminder_text(message),
        "<system-reminder>\nThe following information describes your current session. It replaces earlier versions of this context, including any retained in conversation summaries.\n\nretained\n</system-reminder>",
      )
    None => abort("expected the summarized context to be overridden")
  }
  match active.project(sections("next")) {
    Some(message) => assert_eq(reminder_text(message), updated_reminder)
    None => abort("expected the replacement reminder")
  }
  match active.project([]) {
    Some(message) => assert_eq(reminder_text(message), cleared_reminder)
    None => abort("expected the cleared reminder")
  }
}

///|
/// Source: `runtime-context.spec.ts:75` — both resume arms.
test "overrides context retained in summaries after compaction (runtime-context.spec.ts:75)" {
  compaction_override(false) catch {
    error => abort(error.to_string())
  }
  compaction_override(true) catch {
    error => abort(error.to_string())
  }
}

///|
/// Source: `runtime-context.spec.ts:92` — "keeps the first reminder
/// introductory after unrelated compaction".
test "keeps the first reminder introductory after unrelated compaction (runtime-context.spec.ts:92)" {
  let store = prompt_store()
  let session = create_session(store, "runtime-context-unrelated")
  let original = append_user(session, user_message("user task"))
  let _ = replace_at(session, original.seq, user_message("task summary"))
  let projection = @agent_loop.RuntimeContextProjection::new(store, session)
  match projection.project(sections("retained")) {
    Some(message) => assert_eq(reminder_text(message), initial_reminder)
    None => abort("expected the first reminder")
  }
}

///|
/// Source: `runtime-context.spec.ts:108` — "wraps an update when resuming a
/// previously unframed snapshot".
test "wraps an update when resuming a previously unframed snapshot (runtime-context.spec.ts:108)" {
  let store = prompt_store()
  let session = create_session(store, "runtime-context-unframed")
  let _ = append_user(
    session,
    context_message(
      "Current runtime context. This snapshot supersedes earlier runtime-context snapshots.\n\nnext",
      None,
    ),
  )
  match
    @agent_loop.RuntimeContextProjection::new(store, session).project(
      sections("next"),
    ) {
    Some(message) => assert_eq(reminder_text(message), updated_reminder)
    None => abort("expected an update for the legacy snapshot")
  }
}

///|
/// Source: `runtime-context.spec.ts:115` — "compares recorded contributions
/// independently of the reminder wording".
test "compares recorded contributions independently of the reminder wording (runtime-context.spec.ts:115)" {
  let store = prompt_store()
  let session = create_session(store, "runtime-context-contributions")
  let _ = append_user(
    session,
    context_message("Older reminder wording", Some(sections("retained"))),
  )
  let projection = @agent_loop.RuntimeContextProjection::new(store, session)
  assert_true(projection.project(sections("retained")) is None)
  assert_true(
    projection.project([section_text("new-policy", "retained")]) is Some(_),
  )
  assert_true(
    projection.project([
      section_text("sandbox:policy", "retained"),
      section_text("directory", "/repo"),
    ])
    is Some(_),
  )
}

///|
/// Source: `runtime-context.spec.ts:124` — "refreshes a legacy cleared reminder
/// once and restores the empty snapshot".
test "refreshes a legacy cleared reminder once and restores the empty snapshot (runtime-context.spec.ts:124)" {
  let store = prompt_store()
  let session = create_session(store, "runtime-context-legacy-cleared")
  let _ = append_user(
    session,
    context_message(
      "Current runtime context: none. Earlier runtime-context snapshots no longer apply.",
      None,
    ),
  )
  let projection = @agent_loop.RuntimeContextProjection::new(store, session)
  let message = match projection.project([]) {
    Some(message) => message
    None => abort("expected the refreshed cleared reminder")
  }
  assert_eq(reminder_text(message), cleared_reminder)
  assert_eq(
    message.source,
    @llm.Named(@agent_loop.system_prompt_source, @llm.Snapshot([])),
  )
  let _ = append_user(session, message)
  assert_true(projection.project([]) is None)
  assert_true(
    @agent_loop.RuntimeContextProjection::new(store, session).project([])
    is None,
  )
}

///|
/// Source: `runtime-context.spec.ts:135` — "escapes %s only in the framed text
/// and retains literal contributions".
fn escaping_case(tag : String, escaped : String) -> Unit raise {
  let store = prompt_store()
  let session = create_session(store, "runtime-context-escape")
  let contributions = sections("Directory: /repo/\{tag}/{{literal}}")
  let projection = @agent_loop.RuntimeContextProjection::new(store, session)
  let message = match projection.project(contributions) {
    Some(message) => message
    None => abort("expected a reminder")
  }
  assert_eq(
    reminder_text(message),
    "<system-reminder>\nThe following information describes your current session:\n\nDirectory: /repo/\{escaped}/{{literal}}\n</system-reminder>",
  )
  // The recorded contribution keeps the literal tag.
  assert_eq(
    message.source,
    @llm.Named(@agent_loop.system_prompt_source, @llm.Snapshot(contributions)),
  )
  let _ = append_user(session, message)
  assert_true(projection.project(contributions) is None)
}

///|
/// Source: `runtime-context.spec.ts:135` — the four table rows.
test "escapes closing tags only in the framed text and retains literal contributions (runtime-context.spec.ts:135)" {
  escaping_case("</system-reminder>", "<\\/system-reminder>") catch {
    error => abort(error.to_string())
  }
  escaping_case("</SYSTEM-REMINDER>", "<\\/SYSTEM-REMINDER>") catch {
    error => abort(error.to_string())
  }
  escaping_case("</system-reminder >", "<\\/system-reminder >") catch {
    error => abort(error.to_string())
  }
  escaping_case("</System-Reminder\t\n>", "<\\/System-Reminder\t\n>") catch {
    error => abort(error.to_string())
  }
}
