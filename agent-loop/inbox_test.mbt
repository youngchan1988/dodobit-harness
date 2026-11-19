// The `agent-loop` inbox suite.
//
// Ported from deepseek-harness `packages/core/agent-loop/tests/inbox.spec.ts`
// (278 lines). All seven cases port, each named with the spec line it comes
// from; the fixtures they need beyond `support_test.mbt` are the helpers below.
//
// # Deviations from the TS spec, all deliberate
//
// **The `Number.NaN` half of "normalizes splice coordinates" (`:244`) is
// deleted.** The spec splices with `start` and `deleteCount` both `NaN` and
// expects the messages at the FRONT, because `inbox.ts:207` maps a non-finite
// coordinate to `0`. The port's coordinates are `Int` (`inbox.mbt:579-599`),
// where no index leaves the integer domain, so "not a number" cannot be
// expressed and that half of the guard has no subject; the case establishes the
// same list through the coordinate the TS guard normalizes to — `splice(
// NextTurn, 0, 0, [first, second])` — and asserts the same result. Everything
// else in the case is ported verbatim.
//
// **The spec's `cause` chain is read through the fold's latch.** `:120-121` and
// `:135-136` assert the outer message and then `error.cause.message`. The
// port's `ProjectionError::Rejected` carries one message
// (`session_projection/types.mbt`), so `inbox_apply` LATCHES the inner reason
// into the projection state and `inbox_fold_failure_of` renders it back; the
// two sub-cases assert the latched rendering — which carries the seq AND the
// inner reason — and then the outer message separately, exactly as the spec
// asserts it. See `inbox.mbt:28-40`.
//
// **The shared cell's value is asserted against the fold's own encoding.**
// `:104-107` and `:185-187` compare `snapshot(session).values.inbox` to a TS
// object literal. The port's state domain is `Json`, so the expected value is
// built with the public `messages_to_json` codec (`message_json.mbt`) — the
// same encoder the fold writes through. The comparison is not weakened: it is
// an exact equality against the whole JSON value the cell must hold.
//
// **The spec reaches the facade through `agent.inbox`; the port reaches it
// directly.** `:212` and `:259` drive the driver's `Inbox` record. The port's
// `@agent.Inbox` is non-raising (`agent/types.mbt`) and `ReactLoopInbox`'s
// methods raise, so the facade cannot be bound to that record yet (see
// `inbox.mbt:53-61`); every case drives the facade the spec constructs next to
// it, and the notification subscriptions the spec makes on `ctx` are made on
// `registry.on_notification` instead.
//
// **`ctx.on('session/event', ...)` is `store.on_event(...)`.** The port's two
// feeds are explicit subscriptions (`session/session.mbt`, `agent/registry.mbt`)
// rather than one context-wide bus.

// ---------------------------------------------------------------------------
// The mounted harness
// ---------------------------------------------------------------------------

///|
/// One mounted case: the spec's `inboxAgent()` (`inbox.spec.ts:42-58`) — a
/// context, its store, the projections registry, the agent registry, and the
/// session every handle is bound to.
///
/// The context's service value type is `Unit`: the inbox contributes no service
/// of its own, and the parameter exists only because every handle over a
/// context is generic in it (`cordis/service.mbt`).
struct InboxHarness {
  ctx : @cordis.Context[Unit]
  store : @session.SessionStore
  projections : @session_projection.SessionProjectionRegistry[Unit]
  agents : @agent.AgentRegistry[Unit]
  session : @session.Session
  inbox : @agent_loop.ReactLoopInbox[Unit]
  /// The retained inbox registration the facade reads through.
  handle : @session_projection.ProjectionHandle
}

///|
/// The spec's `new ReactLoopInbox(() => projection.stateOf(session), session,
/// dispatch)` (`inbox.spec.ts:55`): one facade over an existing session, reading
/// through the caller's retained registration and publishing through the
/// caller's notification registry.
fn inbox_for(
  ctx : @cordis.Context[Unit],
  agents : @agent.AgentRegistry[Unit],
  handle : @session_projection.ProjectionHandle,
  session : @session.Session,
) -> @agent_loop.ReactLoopInbox[Unit] {
  let agent = @agent.Agent::new(id=session.id(), session~, ctx~)
  @agent_loop.ReactLoopInbox::new(
    fn() raise { handle.state_of(session) },
    session,
    @agent.agent_events(agents, agent),
  )
}

///|
/// Mount one harness under a fresh session id — the spec's `inboxAgent(rawId)`.
fn inbox_agent(id : String) -> InboxHarness {
  let ctx : @cordis.Context[Unit] = @cordis.Context::new()
  let store = @session.SessionStore::new()
  let projections = @session_projection.SessionProjectionRegistry::new(
    ctx, store,
  )
  let handle = register_inbox(projections)
  let session = inbox_create_session(store, id)
  let agents = @agent.AgentRegistry::new(ctx)
  let inbox = inbox_for(ctx, agents, handle, session)
  { ctx, store, projections, agents, session, inbox, handle, }
}

// ---------------------------------------------------------------------------
// Fixture builders
// ---------------------------------------------------------------------------

///|
/// One session under a caller-chosen id — `ctx.sessions.create(SessionId(id))`
/// (`inbox.spec.ts:53`). The failure arms are unreachable for a fresh id on a
/// fresh store, so they abort rather than report.
fn inbox_create_session(
  store : @session.SessionStore,
  id : String,
) -> @session.Session {
  store.create(id=@session.session_id(id)) catch {
    error => abort("session creation rejected: " + error.message())
  }
}

///|
/// Fork one live session into a fresh child id — the spec's
/// `ctx.sessions.fork(parent, undefined, SessionId(id))` (`inbox.spec.ts:153`),
/// whose boundary is the parent's end.
fn fork_session(
  store : @session.SessionStore,
  parent : @session.Session,
  child_id : String,
) -> @session.Session {
  let child = @session.session_id(child_id)
  store.fork(@session.Live(parent), child_session_id=child) catch {
    error => abort("session fork rejected: " + error.message())
  }
}

///|
/// Register the inbox projection — `ctx.sessionProjections.register(
/// inboxProjectionDefinition)` (`inbox.spec.ts:52`). The returned handle is
/// what the spec's `unregister` releases.
fn register_inbox(
  projections : @session_projection.SessionProjectionRegistry[Unit],
) -> @session_projection.ProjectionHandle {
  projections.register(@agent_loop.inbox_projection_definition()) catch {
    error => abort("inbox projection registration rejected: " + error.message())
  }
}

///|
/// One `agent/inbox/spliced` payload — the spec's inline event-data literal
/// (`inbox.spec.ts:94-96`). `removed_count` is the port's `Int?` spelling of
/// TS's absent `removedCount`.
fn splice_data(
  target : @session.InboxTarget,
  start : Int,
  removed_count : Int?,
  inserted : Array[@llm.Message],
  canceled : Bool,
) -> @session.InboxSplicedData {
  { target, start, removed_count, inserted, canceled, }
}

///|
/// Log one splice straight into the session log, bypassing the facade — the
/// spec's raw `session.append('agent/inbox/spliced', ...)`.
fn append_splice(
  session : @session.Session,
  data : @session.InboxSplicedData,
) -> @session.SessionEvent {
  session.append(@session.AgentInboxSpliced(data)) catch {
    error => abort("splice append rejected: " + error.message())
  }
}

///|
/// The message an abort carries when a facade call fails with something other
/// than the refusal the facade declares.
///
/// The facade's methods are declared with an untyped `raise`
/// (`inbox.mbt:394-541`) and the registry's reads likewise
/// (`session_projection/projection.mbt`), so the compiler cannot prove a catch
/// over them exhaustive. This is the arm that closes each of those matches, and
/// it is unreachable: every refusal the facade produces is a
/// `ProjectionError::Rejected`.
let foreign_refusal : String = "refused by an error the facade does not declare"

// ---------------------------------------------------------------------------
// The facade's operations, as the cases read them
//
// Every wrapper below aborts on a refusal instead of unwinding: the refusals
// the spec asserts are asserted through the three `*_refusal` helpers, so a
// refusal anywhere else is a harness bug rather than a result.
// ---------------------------------------------------------------------------

///|
/// `inbox.nextTurn` (`inbox.spec.ts:102`).
fn next_turn_of(
  inbox : @agent_loop.ReactLoopInbox[Unit],
) -> Array[@llm.Message] {
  inbox.next_turn() catch {
    @session_projection.Rejected(message) =>
      abort("inbox read rejected: " + message)
    _ => abort(foreign_refusal)
  }
}

///|
/// `inbox.nextStep` (`inbox.spec.ts:222`).
fn next_step_of(
  inbox : @agent_loop.ReactLoopInbox[Unit],
) -> Array[@llm.Message] {
  inbox.next_step() catch {
    @session_projection.Rejected(message) =>
      abort("inbox read rejected: " + message)
    _ => abort(foreign_refusal)
  }
}

///|
/// `inbox.append(target, message)` (`inbox.spec.ts:182`).
fn append_of(
  inbox : @agent_loop.ReactLoopInbox[Unit],
  target : @session.InboxTarget,
  message : @llm.Message,
) -> Unit {
  inbox.append(target, message) catch {
    @session_projection.Rejected(message) =>
      abort("inbox append rejected: " + message)
    _ => abort(foreign_refusal)
  }
}

///|
/// `inbox.prepend(target, message)` (`inbox.spec.ts:247`).
fn prepend_of(
  inbox : @agent_loop.ReactLoopInbox[Unit],
  target : @session.InboxTarget,
  message : @llm.Message,
) -> Unit {
  inbox.prepend(target, message) catch {
    @session_projection.Rejected(message) =>
      abort("inbox prepend rejected: " + message)
    _ => abort(foreign_refusal)
  }
}

///|
/// `inbox.replace(id, message)` (`inbox.spec.ts:215`), whose answer is whether
/// the identity was still pending.
fn replace_of(
  inbox : @agent_loop.ReactLoopInbox[Unit],
  message_id : @llm.MessageId,
  message : @llm.Message,
) -> Bool {
  inbox.replace(message_id, message) catch {
    @session_projection.Rejected(message) =>
      abort("inbox replace rejected: " + message)
    _ => abort(foreign_refusal)
  }
}

///|
/// `inbox.remove(id)` (`inbox.spec.ts:249`), whose answer is whether the
/// identity was still pending.
fn remove_of(
  inbox : @agent_loop.ReactLoopInbox[Unit],
  message_id : @llm.MessageId,
) -> Bool {
  inbox.remove(message_id) catch {
    @session_projection.Rejected(message) =>
      abort("inbox remove rejected: " + message)
    _ => abort(foreign_refusal)
  }
}

///|
/// `inbox.splice(...)` (`inbox.spec.ts:246`), whose answer is the messages the
/// splice removed.
fn splice_of(
  inbox : @agent_loop.ReactLoopInbox[Unit],
  target : @session.InboxTarget,
  start : Int,
  delete_count : Int,
  inserted : Array[@llm.Message],
) -> Array[@llm.Message] {
  inbox.splice(target, start, delete_count, inserted) catch {
    @session_projection.Rejected(message) =>
      abort("inbox splice rejected: " + message)
    _ => abort(foreign_refusal)
  }
}

///|
/// `inbox.clear()` (`inbox.spec.ts:263`).
fn clear_of(inbox : @agent_loop.ReactLoopInbox[Unit]) -> Unit {
  inbox.clear() catch {
    @session_projection.Rejected(message) =>
      abort("inbox clear rejected: " + message)
    _ => abort(foreign_refusal)
  }
}

// ---------------------------------------------------------------------------
// The refusals the spec asserts
// ---------------------------------------------------------------------------

///|
/// The message `inbox.nextTurn` refuses with — the spec's
/// `expect(() => first.nextTurn).toThrow(...)` (`inbox.spec.ts:111`). A read
/// that is NOT refused aborts, so a lost throw fails the case.
fn next_turn_refusal(inbox : @agent_loop.ReactLoopInbox[Unit]) -> String {
  try {
    let _ = inbox.next_turn()
    abort("expected a throw")
  } catch {
    @session_projection.Rejected(message) => message
    _ => foreign_refusal
  }
}

///|
/// The message `inbox.append` refuses with (`inbox.spec.ts:250`).
fn append_refusal(
  inbox : @agent_loop.ReactLoopInbox[Unit],
  target : @session.InboxTarget,
  message : @llm.Message,
) -> String {
  try {
    inbox.append(target, message)
    abort("expected a throw")
  } catch {
    @session_projection.Rejected(message) => message
    _ => foreign_refusal
  }
}

///|
/// The message `inbox.replace` refuses with (`inbox.spec.ts:225`).
fn replace_refusal(
  inbox : @agent_loop.ReactLoopInbox[Unit],
  message_id : @llm.MessageId,
  message : @llm.Message,
) -> String {
  try {
    let _ = inbox.replace(message_id, message)
    abort("expected a throw")
  } catch {
    @session_projection.Rejected(message) => message
    _ => foreign_refusal
  }
}

// ---------------------------------------------------------------------------
// The projection, as the cases read it
// ---------------------------------------------------------------------------

///|
/// One unit's value in a consistent cut, or `None` once the registration is
/// released (`inbox.spec.ts:104`).
fn snapshot_state(
  projections : @session_projection.SessionProjectionRegistry[Unit],
  session : @session.Session,
  key : String,
) -> Json? {
  let snapshot = projections.snapshot(session) catch {
    @session_projection.Rejected(message) =>
      abort("snapshot rejected: " + message)
  }
  snapshot.values.get(key)
}

///|
/// The inbox value of one consistent cut —
/// `ctx.sessionProjections.snapshot(session).values.inbox`
/// (`inbox.spec.ts:104`).
fn snapshot_inbox(
  projections : @session_projection.SessionProjectionRegistry[Unit],
  session : @session.Session,
) -> Json {
  let snapshot = projections.snapshot(session) catch {
    @session_projection.Rejected(message) =>
      abort("snapshot rejected: " + message)
  }
  match snapshot.values.get(@agent_loop.inbox_projection_key) {
    Some(value) => value
    None => abort("the snapshot carries no inbox value")
  }
}

///|
/// Whether one consistent cut still carries the inbox unit — the released key
/// leaves the snapshot (`inbox.spec.ts:99`).
fn snapshot_carries_inbox(
  projections : @session_projection.SessionProjectionRegistry[Unit],
  session : @session.Session,
) -> Bool {
  let snapshot = projections.snapshot(session) catch {
    @session_projection.Rejected(message) =>
      abort("snapshot rejected: " + message)
  }
  snapshot.values.get(@agent_loop.inbox_projection_key) is Some(_)
}

///|
/// The fold state a set of pending lists must encode: `{ "next-turn": [...],
/// "next-step": [...] }` — the literal `inbox.spec.ts:104-107` compares
/// against, built through the codec the fold itself writes with.
fn inbox_state_json(
  next_turn : Array[@llm.Message],
  next_step : Array[@llm.Message],
) -> Json {
  Json::object({
    "next-turn": Json::array(@agent_loop.messages_to_json(next_turn)),
    "next-step": Json::array(@agent_loop.messages_to_json(next_step)),
  })
}

///|
/// One pending list of a fold state, decoded back through the inbox codec.
fn state_list(state : Json?, key : String) -> Array[@llm.Message] {
  let state = match state {
    Some(state) => state
    None => abort("the inbox projection holds no state")
  }
  match state {
    Json::Object(fields) =>
      match fields.get(key) {
        Some(Json::Array(items)) =>
          match @agent_loop.messages_from_json(items) {
            Some(messages) => messages
            None => abort("the \{key} list holds an unreadable message")
          }
        _ => abort("the \{key} field is not a JSON array")
      }
    _ => abort("the inbox state is not a JSON object")
  }
}

///|
/// The failure one fold state latched, rendered — the port's stand-in for the
/// spec's outer-message-plus-`cause` pair (`inbox.spec.ts:120-121`).
fn fold_failure_of(
  projections : @session_projection.SessionProjectionRegistry[Unit],
  session : @session.Session,
) -> String? {
  let state = snapshot_state(
    projections, session, @agent_loop.inbox_projection_key,
  )
  let state = match state {
    Some(state) => state
    None => abort("the inbox projection is not registered")
  }
  @agent_loop.inbox_fold_failure_of(state)
}

///|
/// One name in the double quotes the facade's messages use
/// (`inbox.mbt:162` `quoted`).
fn quoted(value : String) -> String {
  "\"" + value + "\""
}

// ---------------------------------------------------------------------------
// The cases
// ---------------------------------------------------------------------------

///|
/// Source: `inbox.spec.ts:85` — "retains inbox reads after the shared
/// registration is released". A released key leaves the registry's snapshots,
/// but both facades keep folding through the registration they were built with.
test "retains inbox reads after the shared registration is released (inbox.spec.ts:85)" {
  let ctx : @cordis.Context[Unit] = @cordis.Context::new()
  let store = @session.SessionStore::new()
  let projections = @session_projection.SessionProjectionRegistry::new(
    ctx, store,
  )
  let handle = register_inbox(projections)
  let session = inbox_create_session(store, "inbox-projection")
  let pending = user_message("pending")
  let _ = append_splice(
    session,
    splice_data(@session.NextTurn, 0, None, [pending], false),
  )
  let agents = @agent.AgentRegistry::new(ctx)
  let first = inbox_for(ctx, agents, handle, session)
  let second = inbox_for(ctx, agents, handle, session)

  assert_eq(next_turn_of(first), [pending])
  assert_eq(next_turn_of(second), [pending])
  assert_eq(
    snapshot_inbox(projections, session),
    inbox_state_json([pending], []),
  )

  handle.dispose()
  assert_false(snapshot_carries_inbox(projections, session))
  assert_eq(next_turn_of(first), [pending])
  clear_of(first)
  assert_eq(next_turn_of(second), [])
}

///|
/// One reconstruction attempt: the log the caller wrote, the registry mounted
/// AFTER it, and the message the first read refused with — the spec's
/// `reconstructPersistedInbox()` (`inbox.spec.ts:60-80`).
struct Reconstruction {
  projections : @session_projection.SessionProjectionRegistry[Unit]
  session : @session.Session
  refusal : String
}

///|
/// The spec's `reconstructPersistedInbox()`: log the supplied splices into a
/// session no projection has seen, mount the registry, and read. The read IS
/// the reconstruction, so its refusal is the result.
fn reconstruct_persisted(
  id : String,
  populate : (@session.Session) -> Unit,
) -> Reconstruction {
  let ctx : @cordis.Context[Unit] = @cordis.Context::new()
  let store = @session.SessionStore::new()
  let session = inbox_create_session(store, id)
  populate(session)
  let projections = @session_projection.SessionProjectionRegistry::new(
    ctx, store,
  )
  let handle = register_inbox(projections)
  let agents = @agent.AgentRegistry::new(ctx)
  let inbox = inbox_for(ctx, agents, handle, session)
  { projections, session, refusal: next_turn_refusal(inbox), }
}

///|
/// Source: `inbox.spec.ts:114` — "rejects invalid durable coordinates and
/// duplicate identities during reconstruction". The spec's `cause` assertions
/// are read back through the fold's latch; see the file header.
test "rejects invalid durable coordinates and duplicate identities during reconstruction (inbox.spec.ts:114)" {
  let out_of_range = reconstruct_persisted("invalid-inbox-range", fn(session) {
    let _ = append_splice(
      session,
      splice_data(@session.NextTurn, 0, Some(1), [], false),
    )
  })
  assert_eq(
    out_of_range.refusal,
    "invalid persisted inbox splice at session seq 0",
  )
  assert_eq(
    fold_failure_of(out_of_range.projections, out_of_range.session),
    Some(
      "invalid persisted inbox splice at session seq 0: invalid inbox splice",
    ),
  )

  let pending = user_message_with_id("duplicate", "duplicate")
  let duplicate = reconstruct_persisted("invalid-inbox-duplicate", fn(session) {
    let _ = append_splice(
      session,
      splice_data(@session.NextTurn, 0, None, [pending], false),
    )
    let _ = append_splice(
      session,
      splice_data(@session.NextStep, 0, None, [pending], false),
    )
  })
  assert_eq(
    duplicate.refusal,
    "invalid persisted inbox splice at session seq 1",
  )
  assert_eq(
    fold_failure_of(duplicate.projections, duplicate.session),
    Some(
      "invalid persisted inbox splice at session seq 1: message " +
      quoted(pending.id.value) +
      " is already pending",
    ),
  )
}

///|
/// Source: `inbox.spec.ts:139` — "projects inherited inbox events in a forked
/// session".
test "projects inherited inbox events in a forked session (inbox.spec.ts:139)" {
  let parent = inbox_agent("inbox-fork-parent")
  let inherited = user_message("parent pending")
  append_of(parent.inbox, @session.NextTurn, inherited)
  let child = fork_session(parent.store, parent.session, "inbox-fork-child")
  let child_inbox = inbox_for(parent.ctx, parent.agents, parent.handle, child)

  assert_eq(
    child.inherited_event_count.value,
    parent.session.snapshot_events().length(),
  )
  assert_eq(next_turn_of(child_inbox), [inherited])

  let own = user_message("child pending")
  append_of(child_inbox, @session.NextTurn, own)
  assert_eq(next_turn_of(child_inbox), [inherited, own])
}

///|
/// Source: `inbox.spec.ts:169` — "updates the projection cell before session
/// observers run".
///
/// The projection registry subscribes to the store at construction
/// (`session_projection/projection.mbt:436`) and the store dispatches its
/// listeners in registration order (`session/session.mbt:18-23`), so the
/// listener below — registered after the mount, on the mounted harness — runs
/// after the fold that advances the cell for the event being delivered. What it
/// asserts is the guarantee that ordering buys: a session observer reading the
/// cell at the event boundary already sees the event folded in. The port's
/// cells also materialize lazily on read (`projection.mbt:304-329`), so that
/// same read would converge even from a listener that ran first — the assertion
/// therefore pins the observable cut, and the registration order above is the
/// mechanism that makes it hold on the live path too.
test "updates the projection cell before session observers run (inbox.spec.ts:169)" {
  let harness = inbox_agent("inbox-live-projection")
  let pending = user_message("direct")
  let observed : Ref[Array[@llm.Message]?] = { val: None, }
  harness.store.on_event(fn(subject, event) {
    if subject.id().value == "inbox-live-projection" &&
      event.data is @session.AgentInboxSpliced(_) {
      observed.val = Some(
        state_list(
          snapshot_state(
            harness.projections,
            harness.session,
            @agent_loop.inbox_projection_key,
          ),
          "next-turn",
        ),
      )
    }
  })

  append_of(harness.inbox, @session.NextTurn, pending)

  assert_eq(observed.val, Some([pending]))
  assert_eq(
    snapshot_inbox(harness.projections, harness.session),
    inbox_state_json([pending], []),
  )
}

///|
/// Source: `inbox.spec.ts:190` — "replaces a pending message by identity across
/// both lists".
test "replaces a pending message by identity across both lists (inbox.spec.ts:190)" {
  let harness = inbox_agent("replace-inbox")
  let inserted : Ref[Array[@llm.Message]] = { val: [], }
  let discarded : Ref[Array[@llm.Message]] = { val: [], }
  let _ = harness.agents.on_notification(
    fn(_agent, notification) {
      match notification {
        @agent.InboxInserted(message) => inserted.val.push(message)
        @agent.InboxDiscarded(message) => discarded.val.push(message)
        _ => ()
      }
      Ok(())
    },
    harness.ctx,
  )
  let original = user_message("original")
  let next_step = user_message("step")
  let replacement = user_message("replacement")
  let edited_step = user_message_with_id(next_step.id.value, "edited step")
  append_of(harness.inbox, @session.NextTurn, original)
  append_of(harness.inbox, @session.NextStep, next_step)

  assert_false(
    replace_of(harness.inbox, @llm.message_id("missing"), replacement),
  )
  assert_true(replace_of(harness.inbox, original.id, replacement))
  assert_true(replace_of(harness.inbox, next_step.id, edited_step))
  assert_eq(next_turn_of(harness.inbox), [replacement])
  assert_eq(next_step_of(harness.inbox), [edited_step])
  assert_eq(discarded.val, [original, next_step])
  assert_eq(inserted.val, [original, next_step, replacement, edited_step])
  assert_eq(
    replace_refusal(harness.inbox, edited_step.id, replacement),
    "message " + quoted(replacement.id.value) + " is already pending",
  )
}

///|
/// Source: `inbox.spec.ts:229` — "normalizes splice coordinates, rejects
/// duplicate identities, and reports missing removals". The spec's `NaN`
/// coordinates are deleted, and the list they establish is built through the
/// coordinate they normalize to; see the file header.
test "normalizes splice coordinates, rejects duplicate identities, and reports missing removals (inbox.spec.ts:229)" {
  let harness = inbox_agent("splice-inbox")
  let first = user_message("first")
  let second = user_message("second")
  let prefixed = user_message("prefixed")

  // `splice('next-turn', NaN, NaN, [first, second])` (`:244`): the TS guard
  // normalizes both coordinates to 0, which is the coordinate `Int` spells the
  // same intent with.
  let _ = splice_of(harness.inbox, @session.NextTurn, 0, 0, [first, second])
  assert_eq(next_turn_of(harness.inbox), [first, second])
  assert_eq(splice_of(harness.inbox, @session.NextTurn, -1, 1, []), [second])
  prepend_of(harness.inbox, @session.NextTurn, prefixed)
  assert_eq(next_turn_of(harness.inbox), [prefixed, first])
  assert_false(remove_of(harness.inbox, second.id))
  assert_eq(
    append_refusal(harness.inbox, @session.NextStep, first),
    "message " + quoted(first.id.value) + " is already pending",
  )
}

///|
/// Source: `inbox.spec.ts:253` — "clears both pending lists as durable
/// cancellations".
test "clears both pending lists as durable cancellations (inbox.spec.ts:253)" {
  let harness = inbox_agent("clear-inbox")
  let discarded : Ref[Array[@llm.Message]] = { val: [], }
  let _ = harness.agents.on_notification(
    fn(_agent, notification) {
      match notification {
        @agent.InboxDiscarded(message) => discarded.val.push(message)
        _ => ()
      }
      Ok(())
    },
    harness.ctx,
  )
  let next_turn = user_message("turn")
  let next_step = user_message("step")
  append_of(harness.inbox, @session.NextTurn, next_turn)
  append_of(harness.inbox, @session.NextStep, next_step)
  let before_clear = harness.session.snapshot_events().length()

  clear_of(harness.inbox)

  assert_eq(next_turn_of(harness.inbox), [])
  assert_eq(next_step_of(harness.inbox), [])
  assert_eq(discarded.val, [next_step, next_turn])
  // The spec maps each spilled event to its data (`:268-273`). Every event a
  // clear appends is an inbox splice, so the port reads the typed payloads
  // straight off the events it spills.
  let events = harness.session.snapshot_events()
  let spilled : Array[@session.InboxSplicedData] = []
  for index = before_clear; index < events.length(); index = index + 1 {
    match events[index].data {
      @session.AgentInboxSpliced(data) => spilled.push(data)
      _ => abort("every event after a clear is an inbox splice")
    }
  }
  assert_eq(spilled, [
    splice_data(@session.NextStep, 0, Some(1), [], true),
    splice_data(@session.NextTurn, 0, Some(1), [], true),
  ])

  clear_of(harness.inbox)
  assert_eq(harness.session.snapshot_events().length(), before_clear + 2)
}
