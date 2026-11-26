// The `agent-loop` runtime-context suite (blackbox).
//
// Ported from deepseek-harness
// `packages/core/agent-loop/tests/system-prompt-projection.spec.ts` (217 lines)
// and `packages/core/agent-loop/tests/runtime-context.spec.ts` (45 lines). Every
// case names the spec line it comes from; the fixtures it shares with the rest
// of the package (`user_message`, `plugin_message`, `roles`, `first_text`) are in
// `support_test.mbt`.
//
// # Adaptations the port forces, and why
//
// * The spec's `sessionStore()` (`system-prompt-projection.spec.ts:14-18`)
//   composes a Cordis context and reaches sessions through `ctx.sessions`. The
//   port's store IS the value (`session/session.mbt`), so a case holds it and
//   calls `create` on it. `RuntimeContextProjection` follows the store's own
//   event feed rather than a context bus (`runtime_context.mbt` header), which
//   is why the runtime case hands that SAME store to the projection.
// * The spec's `commit(...)` (`:27-30`) commits one `SystemPromptCommit` under
//   its own intent. The port splits TS's single `intent` object into the two
//   arguments `Session::append` takes (`runtime_context.mbt:103-112`), so
//   `commit` below writes both spellings.
// * `SystemPromptCommit` and `SystemPromptIntent` carry no `derive(Eq)`, so
//   where the spec compares a whole intent (`expect(x).toEqual({surfaceOp:
//   'append'})`) this suite compares `intent.op` and `intent.source_event_seqs`.
// * `expect(update).toBeUndefined()` is an EMPTY update list here: `project`
//   returns `Array[SystemPromptCommit]`, where the spec's array had an absent
//   element.
// * `session.surface.nodes` is `session.surface().nodes()`, a `Result`, and
//   `session.deriveMessages()` is `session.derive_messages()`, which raises; the
//   readers below unwrap both once.
// * `createSystemMessage(text, SOURCE)` minted a uuid in TS and takes an id
//   source in the port (`runtime_context.mbt` header), so the builder below
//   derives a stable id from the text.

///|
/// The spec's `SOURCE` (`system-prompt-projection.spec.ts:9`), read off the
/// projection's own export rather than restated.
let prompt_source : String = @agent_loop.system_prompt_source

///|
/// The spec's `REPLACING` (`:10`).
let replacing : @agent_loop.SystemPromptDecisionInput = {
  in_history: false,
  starts_series: false,
}

///|
/// The spec's `CONTINUING` (`:11`).
let continuing : @agent_loop.SystemPromptDecisionInput = {
  in_history: true,
  starts_series: false,
}

///|
/// The spec's `NEW_SERIES` (`:12`).
let new_series : @agent_loop.SystemPromptDecisionInput = {
  in_history: true,
  starts_series: true,
}

///|
/// A store with no sessions yet — the spec's `sessionStore()` (`:14-18`).
fn prompt_store() -> @session.SessionStore {
  @session.SessionStore::new()
}

///|
/// The spec's `ctx.sessions.create(SessionId(id))` (`:41`).
fn create_session(
  store : @session.SessionStore,
  id : String,
) -> @session.Session raise @session.SessionError {
  store.create(id=@session.session_id(id))
}

///|
/// The spec's `createSystemMessage(text, SOURCE)` (`:42`), with a deterministic
/// id in place of the uuid the TS constructor minted.
fn system_prompt_message(text : String) -> @llm.Message {
  @llm.create_system_message(id=@llm.message_id("system-prompt-\{text}"), text~)
}

///|
/// The spec's `appendUser` (`:20-25`): a surface append of a user-authored text
/// message.
fn append_user(
  session : @session.Session,
  value : String,
) -> @session.SessionEvent raise @session.SessionError {
  session.append(
    @session.UserMessage(user_message(value)),
    surface_op=@session.Append,
  )
}

///|
/// One surface append of a raw payload — the spec's inline
/// `session.append(type, data, { surfaceOp: 'append' })` with a payload neither
/// `commit` nor `append_user` builds (the multiblock and nontext system nodes).
fn append_event(
  session : @session.Session,
  data : @session.SessionEventData,
) -> @session.SessionEvent raise @session.SessionError {
  session.append(data, surface_op=@session.Append)
}

///|
/// One replacement of exactly `seq`, citing it — the spec's `replaceOf(seq)` as
/// a commit (`:32-35` plus `:119`, `:144`).
fn append_replacement(
  session : @session.Session,
  data : @session.SessionEventData,
  seq : @session.SessionSeq,
) -> @session.SessionEvent raise @session.SessionError {
  session.append(data, surface_op=@session.Replace(seq, seq), source_event_seqs=[
    seq,
  ])
}

///|
/// The spec's `commit(session, turn, decision)` (`:27-30`): the projected system
/// message enters the log under its own intent. `source_event_seqs` stays absent
/// for an append and cites the one shadowed node for a replacement, because the
/// port passes the two halves of the intent separately.
fn commit(
  session : @session.Session,
  turn : Int,
  decision : @agent_loop.SystemPromptCommit,
) -> @session.SessionEvent raise @session.SessionError {
  let data : @session.SessionEventData = @session.SystemMessage({
    turn,
    step: 1,
    message: decision.message,
  })
  match decision.intent.source_event_seqs {
    Some(seqs) =>
      session.append(
        data,
        surface_op=decision.intent.op,
        source_event_seqs=seqs,
      )
    None => session.append(data, surface_op=decision.intent.op)
  }
}

///|
/// The spec's `projection.project(rendered, input)`. The port's `raise` is
/// required — `session.surface().nodes()` can fail — where the spec's returned a
/// promise.
fn project(
  projection : @agent_loop.SystemPromptProjection,
  rendered : String,
  input : @agent_loop.SystemPromptDecisionInput,
) -> Array[@agent_loop.SystemPromptCommit] raise {
  projection.project(rendered, input)
}

///|
/// The update the spec reads as `project(...)[0]` and commits. A case that
/// expects NO update reads the length instead; this helper aborts on that case
/// so a missing commitment cannot pass silently.
fn sole_update(
  updates : Array[@agent_loop.SystemPromptCommit],
) -> @agent_loop.SystemPromptCommit {
  match updates {
    [update] => update
    _ =>
      abort(
        "expected exactly one system-prompt update, got \{updates.length()}",
      )
  }
}

///|
/// The surviving surface nodes — the spec's `session.surface.nodes` (`:97`).
/// A detached copy, because the manager hands out its live array.
fn surface_nodes(session : @session.Session) -> Array[@session.SessionSeq] {
  match session.surface().nodes() {
    Ok(nodes) => nodes.copy()
    Err(error) => abort("surface node read failed: \{error.message()}")
  }
}

///|
/// The derived transcript — the spec's `session.deriveMessages()` (`:52`).
fn derived_messages(
  session : @session.Session,
) -> Array[@llm.Message] raise @session.SessionError {
  session.derive_messages()
}

///|
/// The derived transcript's roles, the shape
/// `deriveMessages().map(m => m.role)` asserts on (`:52`).
fn derived_roles(
  session : @session.Session,
) -> Array[String] raise @session.SessionError {
  roles(derived_messages(session))
}

///|
/// The first block's text of every derived system message — the spec's
/// `deriveMessages().flatMap(m => m.role === 'system' ? [m.content[0]] : [])`
/// (`:171`).
fn system_prompt_texts(
  session : @session.Session,
) -> Array[String] raise @session.SessionError {
  let texts : Array[String] = []
  for message in derived_messages(session) {
    if message.role == @llm.System {
      match first_text(message) {
        Some(text) => texts.push(text)
        None => ()
      }
    }
  }
  texts
}

///|
/// Source: `system-prompt-projection.spec.ts:38` — "clears multiblock and
/// nontext system nodes rather than treating them as dormant".
test "clears multiblock and nontext system nodes rather than treating them as dormant (system-prompt-projection.spec.ts:38)" {
  let store = prompt_store()
  let session = create_session(store, "system-prompt-multiblock")
  let base = system_prompt_message("old")
  let _ = append_event(
    session,
    @session.SystemMessage({
      turn: 1,
      step: 1,
      message: {
        ..base,
        content: [
          @llm.Text({ text: "old ", }),
          @llm.Text({ text: "instructions", }),
        ],
      },
    }),
  )
  let _ = append_user(session, "hello")
  let _ = append_event(
    session,
    @session.SystemMessage({
      turn: 1,
      step: 1,
      message: {
        ..system_prompt_message("tail"),
        content: [@llm.Reasoning({ text: "retained content", })],
      },
    }),
  )
  let projection = @agent_loop.SystemPromptProjection::new(session)
  for update in project(projection, "", continuing) {
    let _ = commit(session, 2, update)
  }
  assert_eq(derived_roles(session), ["user"])
  assert_eq(project(projection, "", continuing).length(), 0)
}

///|
/// Source: `system-prompt-projection.spec.ts:59` — "appends the first rendered
/// prompt, skips an unchanged one, and replaces the retained node on change".
test "appends the first rendered prompt, skips an unchanged one, and replaces the retained node on change (system-prompt-projection.spec.ts:59)" {
  let store = prompt_store()
  let session = create_session(store, "system-prompt-fresh")
  let projection = @agent_loop.SystemPromptProjection::new(session)

  let first = sole_update(project(projection, "v1", replacing))
  assert_eq(first.intent.op, @session.Append)
  assert_true(first.intent.source_event_seqs is None)
  assert_eq(first.message.role, @llm.System)
  // Upstream's `createSystemMessage` attributes to the system-prompt producer,
  // so the source is the first-class `SystemPrompt` kind.
  assert_eq(
    first.message.source,
    @llm.SystemPrompt(@llm.system_prompt_source()),
  )
  let head = commit(session, 1, first)
  let _ = append_user(session, "hello")

  assert_eq(project(projection, "v1", replacing).length(), 0)
  let second = sole_update(project(projection, "v2", replacing))
  assert_eq(second.intent.op, @session.Replace(head.seq, head.seq))
  assert_eq(second.intent.source_event_seqs, Some([head.seq]))
  let replaced = commit(session, 2, second)
  assert_eq(surface_nodes(session)[0], replaced.seq)
  assert_eq(project(projection, "v2", replacing).length(), 0)

  // An emptied prompt keeps the head node with empty content, which projects to
  // no wire message.
  let emptied = sole_update(project(projection, "", replacing))
  assert_eq(emptied.message.content.length(), 0)
  let emptied_node = commit(session, 3, emptied)
  assert_eq(derived_roles(session), ["user"])
  assert_eq(project(projection, "", replacing).length(), 0)
  // The spec only pins the operation here (`{ op: 'replace' }`); the node it
  // rewrites is the emptied one, which now holds the head position.
  let third = sole_update(project(projection, "v3", replacing))
  assert_eq(
    third.intent.op,
    @session.Replace(emptied_node.seq, emptied_node.seq),
  )
}

///|
/// Source: `system-prompt-projection.spec.ts:87` — "reserves an empty head
/// before user history and replaces it when a prompt appears".
test "reserves an empty head before user history and replaces it when a prompt appears (system-prompt-projection.spec.ts:87)" {
  let store = prompt_store()
  let session = create_session(store, "system-prompt-empty-head")
  let projection = @agent_loop.SystemPromptProjection::new(session)
  let first = sole_update(project(projection, "", replacing))
  assert_eq(first.intent.op, @session.Append)
  assert_eq(first.message.content.length(), 0)
  let head = commit(session, 1, first)
  let human = user_message("hello")
  let user = append_event(session, @session.UserMessage(human))
  assert_eq(surface_nodes(session), [head.seq, user.seq])
  assert_eq(derived_roles(session), ["user"])
  assert_eq(project(projection, "", replacing).length(), 0)

  let next = sole_update(
    project(projection, "Follow this guidance.", replacing),
  )
  assert_eq(next.intent.op, @session.Replace(head.seq, head.seq))
  assert_eq(next.intent.source_event_seqs, Some([head.seq]))
  let replacement = commit(session, 2, next)
  assert_eq(surface_nodes(session), [replacement.seq, user.seq])
  assert_eq(derived_messages(session), [next.message, human])
}

///|
/// Source: `system-prompt-projection.spec.ts:114` — "reads the surviving system
/// node from the log, including one restored as \"no prompt\"".
test "reads the surviving system node from the log, including one restored as \"no prompt\" (system-prompt-projection.spec.ts:114)" {
  let store = prompt_store()
  let session = create_session(store, "system-prompt-replay")
  let stale = append_event(
    session,
    @session.SystemMessage({
      turn: 1,
      step: 1,
      message: system_prompt_message("stale"),
    }),
  )
  let _ = append_user(session, "hello")
  let current = append_replacement(
    session,
    @session.SystemMessage({
      turn: 2,
      step: 1,
      message: system_prompt_message("current"),
    }),
    stale.seq,
  )

  let projection = @agent_loop.SystemPromptProjection::new(session)
  assert_eq(project(projection, "current", replacing).length(), 0)
  let next = sole_update(project(projection, "next", replacing))
  assert_eq(next.intent.op, @session.Replace(current.seq, current.seq))
  assert_eq(next.intent.source_event_seqs, Some([current.seq]))

  let empty_session = create_session(store, "system-prompt-empty-replay")
  let empty = append_event(
    empty_session,
    @session.SystemMessage({
      turn: 1,
      step: 1,
      message: system_prompt_message(""),
    }),
  )
  let _ = append_user(empty_session, "hello")
  let empty_projection = @agent_loop.SystemPromptProjection::new(empty_session)
  assert_eq(project(empty_projection, "", replacing).length(), 0)
  let now_present = sole_update(
    project(empty_projection, "now present", replacing),
  )
  assert_eq(now_present.intent.op, @session.Replace(empty.seq, empty.seq))
  assert_eq(now_present.intent.source_event_seqs, Some([empty.seq]))
}

///|
/// Source: `system-prompt-projection.spec.ts:133` — "appends again after a
/// replacement shadowed a system node that was not the head".
test "appends again after a replacement shadowed a system node that was not the head (system-prompt-projection.spec.ts:133)" {
  let store = prompt_store()
  let session = create_session(store, "system-prompt-shadowed")
  let projection = @agent_loop.SystemPromptProjection::new(session)
  let _ = append_user(session, "before any prompt")
  let late = sole_update(project(projection, "late prompt", replacing))
  assert_eq(late.intent.op, @session.Append)
  let node = commit(session, 1, late)
  assert_eq(surface_nodes(session).search(node.seq), Some(1))
  assert_eq(project(projection, "late prompt", replacing).length(), 0)

  let _ = append_replacement(
    session,
    @session.UserMessage(plugin_message("test-compaction", "summary")),
    node.seq,
  )
  let again = sole_update(project(projection, "late prompt", replacing))
  assert_eq(again.intent.op, @session.Append)
  assert_true(again.intent.source_event_seqs is None)
}

///|
/// Source: `system-prompt-projection.spec.ts:151` — "appends a changed prompt
/// after cached history on an in-history route while the series continues".
test "appends a changed prompt after cached history on an in-history route while the series continues (system-prompt-projection.spec.ts:151)" {
  let store = prompt_store()
  let session = create_session(store, "system-prompt-in-history")
  let projection = @agent_loop.SystemPromptProjection::new(session)
  let head = commit(
    session,
    1,
    sole_update(project(projection, "v1", continuing)),
  )
  let _ = append_user(session, "hello")

  assert_eq(project(projection, "v1", continuing).length(), 0)
  let update = sole_update(project(projection, "v2", continuing))
  assert_eq(update.intent.op, @session.Append)
  let appended = commit(session, 2, update)
  // Between the head and the appended prompt sits the cached user history.
  assert_eq(surface_nodes(session).length(), 3)
  assert_eq(surface_nodes(session)[0], head.seq)
  assert_eq(surface_nodes(session)[2], appended.seq)
  assert_eq(derived_roles(session), ["system", "user", "system"])
  assert_eq(project(projection, "v2", continuing).length(), 0)

  // The effective prompt is the latest surviving node: a further change
  // compares against it.
  let _ = append_user(session, "more")
  let third = sole_update(project(projection, "v3", continuing))
  assert_eq(third.intent.op, @session.Append)
  let _ = commit(session, 3, third)
  assert_eq(system_prompt_texts(session), ["v1", "v2", "v3"])
}

///|
/// Source: `system-prompt-projection.spec.ts:175` — "re-baselines node 0 and
/// empties later active nodes at a series start".
test "re-baselines node 0 and empties later active nodes at a series start (system-prompt-projection.spec.ts:175)" {
  let store = prompt_store()
  let session = create_session(store, "system-prompt-series-start")
  let projection = @agent_loop.SystemPromptProjection::new(session)
  let head = commit(
    session,
    1,
    sole_update(project(projection, "v1", continuing)),
  )
  let _ = append_user(session, "hello")

  // A new series already costs the cache, so the change folds into node 0.
  let rebased = sole_update(project(projection, "v2", new_series))
  assert_eq(rebased.intent.op, @session.Replace(head.seq, head.seq))
  assert_eq(rebased.intent.source_event_seqs, Some([head.seq]))
  let new_head = commit(session, 2, rebased)
  assert_eq(surface_nodes(session)[0], new_head.seq)

  let _ = append_user(session, "again")
  let later = commit(
    session,
    3,
    sole_update(project(projection, "v3", continuing)),
  )
  let updates = project(projection, "v4", new_series)
  assert_eq(updates.length(), 2)
  // Later active nodes are emptied first, then node 0 is re-baselined.
  assert_eq(updates[0].intent.op, @session.Replace(later.seq, later.seq))
  assert_eq(updates[0].intent.source_event_seqs, Some([later.seq]))
  assert_eq(updates[1].intent.op, @session.Replace(new_head.seq, new_head.seq))
  assert_eq(updates[1].intent.source_event_seqs, Some([new_head.seq]))
  for update in updates {
    let _ = commit(session, 4, update)
  }
  assert_eq(system_prompt_texts(session), ["v4"])
  assert_eq(project(projection, "v4", continuing).length(), 0)
}

///|
/// Source: `system-prompt-projection.spec.ts:198` — "empties all active nodes
/// when clearing an in-history prompt".
test "empties all active nodes when clearing an in-history prompt (system-prompt-projection.spec.ts:198)" {
  let store = prompt_store()
  let session = create_session(store, "system-prompt-in-history-clear")
  let projection = @agent_loop.SystemPromptProjection::new(session)
  let _ = commit(session, 1, sole_update(project(projection, "v1", continuing)))
  let _ = append_user(session, "hello")
  let update = commit(
    session,
    2,
    sole_update(project(projection, "v2", continuing)),
  )

  let cleared = project(projection, "", continuing)
  assert_eq(cleared.length(), 2)
  assert_eq(cleared[0].intent.op, @session.Replace(update.seq, update.seq))
  assert_eq(cleared[0].intent.source_event_seqs, Some([update.seq]))
  for empty in cleared {
    assert_eq(empty.message.content.length(), 0)
    let _ = commit(session, 3, empty)
  }
  assert_eq(derived_roles(session), ["user"])
  assert_eq(project(projection, "", continuing).length(), 0)
  let rebased = project(projection, "v3", replacing)
  assert_eq(rebased.length(), 1)
  assert_eq(rebased[0].message.content, [@llm.Text({ text: "v3", })])
}

///|
/// Source: `runtime-context.spec.ts:17` — "restores the latest visible owned
/// snapshot and ignores other sessions".
test "restores the latest visible owned snapshot and ignores other sessions (runtime-context.spec.ts:17)" {
  let store = prompt_store()
  let session = create_session(store, "runtime-context-replay")
  let retained = append_event(
    session,
    @session.UserMessage(plugin_message(prompt_source, "retained")),
  )
  let shadowed = append_event(
    session,
    @session.UserMessage(plugin_message(prompt_source, "shadowed")),
  )
  let _ = append_replacement(
    session,
    @session.UserMessage(plugin_message("test-compaction", "summary")),
    shadowed.seq,
  )

  let projection = @agent_loop.RuntimeContextProjection::new(store, session)
  assert_true(surface_nodes(session).contains(retained.seq))
  assert_true(projection.project("retained", []) is None)
  let sections : Array[@llm.ContextSnapshotSection] = [
    { name: "sandbox:policy", text: "policy", },
  ]
  match projection.project("next", sections) {
    Some(message) =>
      assert_eq(
        message.source,
        @llm.Named(prompt_source, @llm.Snapshot(sections)),
      )
    None => abort("expected a runtime-context snapshot")
  }

  let other = create_session(store, "runtime-context-other")
  let _ = append_event(
    other,
    @session.UserMessage(plugin_message(prompt_source, "other")),
  )
  assert_true(projection.project("retained", []) is None)

  // Beyond the spec, which only ever projects the empty section list into a
  // `None`: both source branches of `runtime_context.mbt:420-429` are pinned
  // here, so a cleared snapshot cannot silently acquire the section form (or
  // the live one lose it).
  match projection.project("no sections", []) {
    Some(message) =>
      assert_eq(message.source, @llm.Named(prompt_source, @llm.Undeclared))
    None => abort("expected a runtime-context snapshot")
  }
  match projection.project("", []) {
    Some(message) => {
      assert_eq(message.content, [
        @llm.Text({ text: @agent_loop.cleared_runtime_context, }),
      ])
      assert_eq(message.source, @llm.Named(prompt_source, @llm.Undeclared))
    }
    None => abort("expected the cleared runtime-context marker")
  }
}
