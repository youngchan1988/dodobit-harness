// Driver-owned durable agent inbox projection and command facade.
//
// Ported from deepseek-harness `packages/core/agent-loop/src/inbox.ts`
// (244 lines): the `inboxProjectionDefinition` fold (`:21-65`) and the
// `ReactLoopInbox` facade (`:74-243`).
//
// # Deviations from the TS source, all deliberate
//
// **The fold state is JSON, so the messages are encoded.** `:57-63` says the
// wire value "is the fold state itself: every pending message already
// round-trips the session log as lossless JSON". The port's projection state
// domain is `Json` (`session_projection/types.mbt`) while `@llm.Message` is a
// typed vocabulary, so `message_json.mbt` — its header explains where that
// codec belongs — carries the encode/decode pair and this module is its sole
// consumer. The state shape is the TS one: `{ "next-turn": [...],
// "next-step": [...] }`.
//
// **zod becomes a validator function.** `:21-24` declares the state schema as
// `z.object({...}).readonly()` and `:58-62` reuses it as the wire view schema.
// `ProjectionDefinition.state_schema` is `(Json) -> Result[Unit, String]`
// (`session_projection/types.mbt`), so `inbox_state_schema` below is that
// function and both the `state_schema` and `wire.view_schema` slots take it.
// The TS `z.custom<UserMessage>()` member is a pass-through — it asserts
// nothing about a message — so the port's message decode is stricter than the
// schema it replaces; the entries the schema previously waved through were
// rejected one step later anyway, by the duplicate-identity scan.
//
// **A rejected splice is latched, not thrown.** `:53-55` catches the fold's
// own failure and rethrows it wrapped as `invalid persisted inbox splice at
// session seq <seq>`, so a durable log holding an impossible splice makes the
// projection unreadable. The port's `ProjectionDefinition.apply` returns
// `Json` and cannot raise (`session_projection/types.mbt`), so `inbox_apply`
// LATCHES the failure into the same state object under a `"failed"` key and
// every later event leaves the latch alone, which is what the TS throw does to
// the fold by aborting it. `ReactLoopInbox::current` then raises the very
// message TS throws, at the very boundary TS throws it — the first read.
// What has no counterpart is the `cause` chain: `ProjectionError::Rejected`
// carries one message, so the inner reason ("invalid inbox splice", or
// `message "<id>" is already pending`) rides the latch and is read back by
// `inbox_fold_failure`, which the whitebox suite asserts.
//
// **`Number.isSafeInteger` has no subject.** `:37-39` guards `splice.start`
// and `removedCount` against a value JSON can carry but the fold cannot index
// with. Both are `Int` here, so every value is integral by construction; the
// reachable half of the guard — non-negative, in range — is kept verbatim.
// `Math.trunc` at `:207` / `:212` is likewise a no-op on `Int`, and
// `Number.isNaN` at `:208` / `:214` cannot hold.
//
// **`toSpliced` is written out.** `:42` and `:218` use the copying
// `Array.prototype.toSpliced`; the port builds the result array directly
// (`splice_messages`), which is the same copy-don't-mutate contract.
//
// **`ReactLoopInbox`'s methods raise; the `@agent.Inbox` record is
// non-raising.** The spec REQUIRES the facade to throw: `inbox.spec.ts:111`
// asserts `first.nextTurn` throws once the registration is gone, and
// `:250` asserts a duplicate append throws. `@agent.Inbox` declares its eight
// operations without `raise` (`agent/types.mbt`), so this facade cannot be
// bound to that record — a narrowing stage 5 took that this stage does not
// undo. Binding the facet to the record is the `AgentLoop` service's
// constructor work (stage 12 of this chain), which must widen the record's
// eight function types; the delivery note records this as a known limitation.
//
// **The state is read through a construction-time reader.** rc.3
// (`5ecf33aab1`) replaces the registry read with
// `constructor(readState: () => InboxState, session, dispatch)`; the port takes
// the same reader as `read_state : () -> Json raise`, supplied by the caller
// from a retained `ProjectionHandle`. Two consequences follow: the reader is
// the only way this facade observes pending input, and the old
// "projection registration is not active" refusal is GONE — a retained handle
// keeps folding through its original registration after release
// (`session_projection/projection.mbt` `ProjectionHandle`), so a released key
// still reads. What can still refuse is the fold latch below.

///|
/// The projection key the inbox registers under. Source: `:28` `key`.
pub let inbox_projection_key : String = "inbox"

///|
/// The fold state's version. Source: `:64` `stateVersion`.
pub let inbox_state_version : Int = 1

///|
/// One decoded fold state: the two pending lists in `InboxTarget` order.
priv struct InboxFold {
  next_turn : Array[@llm.Message]
  next_step : Array[@llm.Message]
}

///|
/// A splice the fold refused, with the durable seq it arrived at.
priv struct InboxFoldFailure {
  seq : Int
  message : String
}

///|
/// The state a session with no pending input starts from.
/// Source: `:30` `init`.
fn inbox_init() -> Json {
  Json::object({ "next-turn": Json::array([]), "next-step": Json::array([]) })
}

///|
/// Encode one decoded fold state.
fn inbox_fold_to_json(fold : InboxFold) -> Json {
  Json::object({
    "next-turn": Json::array(messages_to_json(fold.next_turn)),
    "next-step": Json::array(messages_to_json(fold.next_step)),
  })
}

///|
/// Encode one latched fold failure beside the lists it was refused on.
fn inbox_failure_to_json(fold : InboxFold, failure : InboxFoldFailure) -> Json {
  let fields : Map[String, Json] = Map([])
  fields["next-turn"] = Json::array(messages_to_json(fold.next_turn))
  fields["next-step"] = Json::array(messages_to_json(fold.next_step))
  fields["failed"] = Json::object({
    "seq": Json::number(failure.seq.to_double()),
    "message": Json::string(failure.message),
  })
  Json::object(fields)
}

///|
/// Read the latch out of a fold state, when one was recorded.
fn inbox_fold_failure(value : Json) -> InboxFoldFailure? {
  match as_object(value).bind(entry => entry.get("failed")).bind(as_object) {
    None => None
    Some(failure) =>
      match
        (
          failure.get("seq").bind(as_number),
          failure.get("message").bind(as_string),
        ) {
        (Some(seq), Some(message)) => Some({ seq: seq.to_int(), message, })
        _ => None
      }
  }
}

///|
/// Read one pending list out of the fold state.
fn inbox_list(
  value : Json,
  key : String,
) -> Result[Array[@llm.Message], String] {
  match as_object(value).bind(entry => entry.get(key)).bind(as_array) {
    None => Err("inbox state field \{quoted(key)} must be a JSON array")
    Some(entries) =>
      match messages_from_json(entries) {
        Some(messages) => Ok(messages)
        None =>
          Err("inbox state field \{quoted(key)} holds an unreadable message")
      }
  }
}

///|
/// Decode the whole fold state.
fn inbox_fold_from_json(value : Json) -> Result[InboxFold, String] {
  let next_turn = inbox_list(value, "next-turn")
  let next_step = inbox_list(value, "next-step")
  match (next_turn, next_step) {
    (Ok(next_turn), Ok(next_step)) => Ok({ next_turn, next_step, })
    (Err(message), _) => Err(message)
    (_, Err(message)) => Err(message)
  }
}

///|
/// Wrap a name in the double quotes the TS messages use.
fn quoted(value : String) -> String {
  "\"" + value + "\""
}

///|
/// Reject a fold state the projections cannot read. Source: `:21-24`
/// `inboxProjectionSchema`, reached through `stateSchema` and `wire.viewSchema`.
fn inbox_state_schema(value : Json) -> Result[Unit, String] {
  match inbox_fold_from_json(value) {
    Ok(_) => Ok(())
    Err(message) => Err(message)
  }
}

///|
/// Copy one list with `delete_count` members replaced by `inserted`, starting
/// at `start`. The copy-don't-mutate contract of `toSpliced` (`:42`).
fn splice_messages(
  inbox : Array[@llm.Message],
  start : Int,
  delete_count : Int,
  inserted : Array[@llm.Message],
) -> Array[@llm.Message] {
  let spliced : Array[@llm.Message] = []
  for index = 0; index < start; index = index + 1 {
    spliced.push(inbox[index])
  }
  for message in inserted {
    spliced.push(message)
  }
  for index = start + delete_count; index < inbox.length(); index = index + 1 {
    spliced.push(inbox[index])
  }
  spliced
}

///|
/// The members of one list in `[start, stop)`.
fn slice_messages(
  inbox : Array[@llm.Message],
  start : Int,
  stop : Int,
) -> Array[@llm.Message] {
  let sliced : Array[@llm.Message] = []
  for index = start; index < stop; index = index + 1 {
    sliced.push(inbox[index])
  }
  sliced
}

///|
/// Find the first duplicate identity in one scan order, or `None`.
fn duplicate_identity(values : Array[@llm.Message]) -> @llm.Message? {
  let ids : Map[String, Unit] = Map([])
  for message in values {
    if ids.contains(message.id.value) {
      return Some(message)
    }
    ids[message.id.value] = ()
  }
  None
}

///|
/// The two pending lists of one fold, keyed the way `inbox_mutate` addresses
/// them.
fn inbox_target_list(
  fold : InboxFold,
  target : @session.InboxTarget,
) -> Array[@llm.Message] {
  match target {
    NextTurn => fold.next_turn
    NextStep => fold.next_step
  }
}

///|
/// Replace one list of a fold.
fn inbox_fold_with(
  fold : InboxFold,
  target : @session.InboxTarget,
  list : Array[@llm.Message],
) -> InboxFold {
  match target {
    NextTurn => { next_turn: list, next_step: fold.next_step, }
    NextStep => { next_turn: fold.next_turn, next_step: list, }
  }
}

///|
/// The duplicate scan's order: the mutated list first, then the other one.
/// Source: `:44-46` and `:220-222` — the target's list is always scanned
/// before its sibling.
fn inbox_scan_order(
  fold : InboxFold,
  target : @session.InboxTarget,
  list : Array[@llm.Message],
) -> Array[@llm.Message] {
  let scanned : Array[@llm.Message] = []
  for message in list {
    scanned.push(message)
  }
  let sibling = match target {
    NextTurn => fold.next_step
    NextStep => fold.next_turn
  }
  for message in sibling {
    scanned.push(message)
  }
  scanned
}

///|
/// Apply one splice to a decoded fold, or report the reason it is impossible.
/// The `try` body of `:34-52`, with `invalid inbox splice` as the only failure
/// that carries no identity.
fn apply_splice(
  fold : InboxFold,
  splice : @session.InboxSplicedData,
) -> Result[InboxFold, String] {
  let inbox = inbox_target_list(fold, splice.target)
  let removed_count = match splice.removed_count {
    Some(count) => count
    None => 0
  }
  if splice.start < 0 ||
    splice.start > inbox.length() ||
    removed_count < 0 ||
    splice.start + removed_count > inbox.length() {
    return Err("invalid inbox splice")
  }
  let next = splice_messages(
    inbox,
    splice.start,
    removed_count,
    splice.inserted,
  )
  match duplicate_identity(inbox_scan_order(fold, splice.target, next)) {
    Some(message) =>
      Err("message \{quoted(message.id.value)} is already pending")
    None => Ok(inbox_fold_with(fold, splice.target, next))
  }
}

///|
/// The standard inbox fold: reconstruct pending input and latch a failure
/// rather than let an invalid durable splice history read as valid.
/// Source: `:27-65` `inboxProjectionDefinition.apply`.
fn inbox_apply(state : Json, event : @session.SessionEvent) -> Json {
  // A latched failure is terminal: TS aborts the fold by throwing, so no later
  // event can revise what the log already proved unreadable.
  if inbox_fold_failure(state) is Some(_) {
    return state
  }
  let splice = match event.data {
    AgentInboxSpliced(splice) => splice
    _ => return state
  }
  let fold = match inbox_fold_from_json(state) {
    Ok(fold) => fold
    Err(message) =>
      // The state itself is unreadable, which only a foreign writer can
      // produce; latch it under the seq that exposed it.
      return inbox_failure_to_json({ next_turn: [], next_step: [], }, {
        seq: event.seq.value,
        message,
      })
  }
  match apply_splice(fold, splice) {
    Ok(next) => inbox_fold_to_json(next)
    Err(message) =>
      inbox_failure_to_json(fold, { seq: event.seq.value, message, })
  }
}

///|
/// The wire view of the fold state: the state itself.
/// Source: `:57-63` `wire`.
fn inbox_view(state : Json) -> Json {
  state
}

///|
/// The standard fold that reconstructs pending input and rejects invalid
/// durable splice history. Source: `:26-65` `inboxProjectionDefinition`.
pub fn inbox_projection_definition() -> @session_projection.ProjectionDefinition {
  @session_projection.ProjectionDefinition::new(
    inbox_projection_key,
    inbox_state_schema,
    fn(_header, _inherited) { inbox_init() },
    inbox_apply,
    wire=@session_projection.ProjectionWire::new(inbox_state_schema, inbox_view),
    state_version=inbox_state_version,
  )
}

///|
/// The latched failure a fold state carries, when it carries one. The port's
/// stand-in for the TS `cause` chain; see the file header.
pub fn inbox_fold_failure_of(state : Json) -> String? {
  match inbox_fold_failure(state) {
    Some(failure) =>
      Some(
        "invalid persisted inbox splice at session seq \{failure.seq}: \{failure.message}",
      )
    None => None
  }
}

///|
/// Driver-owned durable Inbox implementation used by ReactLoopAgent and
/// focused provider tests. Source: `:74-243` `ReactLoopInbox`.
pub struct ReactLoopInbox[V] {
  /// The caller-owned reader for this session's live inbox cell.
  priv read_state : () -> Json raise
  priv dispatch : @agent.AgentEventDispatch[V]
  priv session : @session.Session
}

///|
/// Bind one facade to the reader that yields this session's inbox state, the
/// session whose durable events store pending input, and the dispatch that
/// publishes its lifecycle notifications.
/// Source: `:74-81` — `constructor(readState, session, dispatch)`.
pub fn[V] ReactLoopInbox::new(
  read_state : () -> Json raise,
  session : @session.Session,
  dispatch : @agent.AgentEventDispatch[V],
) -> ReactLoopInbox[V] {
  { read_state, session, dispatch, }
}

///|
/// Read the current durable projection state, or report why it cannot be read.
/// Source: `:186-195` `current`, narrowed to the reader and the fold latch.
fn[V] ReactLoopInbox::current(self : ReactLoopInbox[V]) -> InboxFold raise {
  let state = (self.read_state)()
  match inbox_fold_failure(state) {
    Some(failure) =>
      raise @session_projection.ProjectionError::Rejected(
        "invalid persisted inbox splice at session seq \{failure.seq}",
      )
    None => ()
  }
  match inbox_fold_from_json(state) {
    Ok(fold) => fold
    Err(message) => raise @session_projection.ProjectionError::Rejected(message)
  }
}

///|
/// Prompts awaiting individual turns. Source: `:82-84` `get nextTurn`.
pub fn[V] ReactLoopInbox::next_turn(
  self : ReactLoopInbox[V],
) -> Array[@llm.Message] raise {
  self.current().next_turn
}

///|
/// Input awaiting the next step boundary. Source: `:87-89` `get nextStep`.
pub fn[V] ReactLoopInbox::next_step(
  self : ReactLoopInbox[V],
) -> Array[@llm.Message] raise {
  self.current().next_step
}

///|
/// Whether either pending-message list contains work.
/// Source: `:92-95` `get hasPending`.
pub fn[V] ReactLoopInbox::has_pending(self : ReactLoopInbox[V]) -> Bool raise {
  let state = self.current()
  state.next_turn.length() > 0 || state.next_step.length() > 0
}

///|
/// Durably cancel all pending input, clearing next-step before next-turn.
/// Source: `:98-101` `clear`.
pub fn[V] ReactLoopInbox::clear(self : ReactLoopInbox[V]) -> Unit raise {
  let _ = self.splice(NextStep, 0, self.next_step().length(), [])
  let _ = self.splice(NextTurn, 0, self.next_turn().length(), [])
}

///|
/// Remove and return the complete batch proposed for one step.
///
/// - `target` — whether this boundary also consumes one queued turn.
/// - `turn` — turn that will own the claimed batch.
///
/// Returns next-step input followed by the queued turn, when requested.
/// Source: `:109-114` `claim`.
pub fn[V] ReactLoopInbox::claim(
  self : ReactLoopInbox[V],
  target : @session.InboxTarget,
  turn : Int,
) -> Array[@llm.Message] raise {
  let claimed = self.mutate(NextStep, 0, self.next_step().length(), [], false)
  if target is NextTurn {
    let queued = self.mutate(NextTurn, 0, 1, [], false)
    for message in queued {
      claimed.push(message)
    }
  }
  for message in claimed {
    self.dispatch.emit(@agent.InboxClaimed(message, turn))
  }
  claimed
}

///|
/// Append one message to a pending list. Source: `:121-123` `append`.
pub fn[V] ReactLoopInbox::append(
  self : ReactLoopInbox[V],
  target : @session.InboxTarget,
  message : @llm.Message,
) -> Unit raise {
  let length = inbox_target_list(self.current(), target).length()
  let _ = self.splice(target, length, 0, [message])
}

///|
/// Prepend one message to a pending list. Source: `:130-132` `prepend`.
pub fn[V] ReactLoopInbox::prepend(
  self : ReactLoopInbox[V],
  target : @session.InboxTarget,
  message : @llm.Message,
) -> Unit raise {
  let _ = self.splice(target, 0, 0, [message])
}

///|
/// Replace one pending message in place.
///
/// Returns whether the message was still pending.
/// Source: `:140-145` `replace`.
pub fn[V] ReactLoopInbox::replace(
  self : ReactLoopInbox[V],
  message_id : @llm.MessageId,
  new_message : @llm.Message,
) -> Bool raise {
  match self.locate(message_id) {
    None => false
    Some(location) => {
      let _ = self.splice(location.0, location.1, 1, [new_message])
      true
    }
  }
}

///|
/// Remove one pending message.
///
/// Returns whether the message was still pending.
/// Source: `:152-157` `remove`.
pub fn[V] ReactLoopInbox::remove(
  self : ReactLoopInbox[V],
  message_id : @llm.MessageId,
) -> Bool raise {
  match self.locate(message_id) {
    None => false
    Some(location) => {
      let _ = self.splice(location.0, location.1, 1, [])
      true
    }
  }
}

///|
/// Apply standard splice semantics and durably record the normalized result.
/// Source: `:167-174` `splice`.
pub fn[V] ReactLoopInbox::splice(
  self : ReactLoopInbox[V],
  target : @session.InboxTarget,
  start : Int,
  delete_count : Int,
  inserted : Array[@llm.Message],
) -> Array[@llm.Message] raise {
  self.mutate(target, start, delete_count, inserted, true)
}

///|
/// Locate one pending identity across both owned lists.
/// Source: `:177-184` `locate`.
fn[V] ReactLoopInbox::locate(
  self : ReactLoopInbox[V],
  message_id : @llm.MessageId,
) -> (@session.InboxTarget, Int)? raise {
  let state = self.current()
  let targets : Array[@session.InboxTarget] = [NextTurn, NextStep]
  for target in targets {
    let inbox = inbox_target_list(state, target)
    for index = 0; index < inbox.length(); index = index + 1 {
      if inbox[index].id == message_id {
        return Some((target, index))
      }
    }
  }
  None
}

///|
/// Commit one normalized mutation and publish its live events.
/// Source: `:198-243` `mutate`.
fn[V] ReactLoopInbox::mutate(
  self : ReactLoopInbox[V],
  target : @session.InboxTarget,
  start : Int,
  delete_count : Int,
  inserted : Array[@llm.Message],
  discard_removed : Bool,
) -> Array[@llm.Message] raise {
  let state = self.current()
  let inbox = inbox_target_list(state, target)
  let offset = start
  let actual_start = if offset < 0 {
    // `:209-211` — a negative offset counts back from the end and clamps at 0.
    let from_end = inbox.length() + offset
    if from_end > 0 {
      from_end
    } else {
      0
    }
    // `:211` — past the end clamps to the end.
  } else if offset < inbox.length() {
    offset
  } else {
    inbox.length()
  }
  let clamped_delete_count = if delete_count > 0 { delete_count } else { 0 }
  let room = inbox.length() - actual_start
  let actual_delete_count = if clamped_delete_count < room {
    clamped_delete_count
  } else {
    room
  }
  if actual_delete_count == 0 && inserted.length() == 0 {
    return []
  }
  let candidate = splice_messages(
    inbox, actual_start, actual_delete_count, inserted,
  )
  match duplicate_identity(inbox_scan_order(state, target, candidate)) {
    Some(message) =>
      raise @session_projection.ProjectionError::Rejected(
        "message \{quoted(message.id.value)} is already pending",
      )
    None => ()
  }
  let canceled = discard_removed && actual_delete_count > 0
  let removed = slice_messages(
    inbox,
    actual_start,
    actual_start + actual_delete_count,
  )
  let event = self.session.append(
    AgentInboxSpliced({
      target,
      start: actual_start,
      removed_count: if actual_delete_count == 0 {
        None
      } else {
        Some(actual_delete_count)
      },
      inserted,
      canceled,
    }),
  )
  if discard_removed {
    for message in removed {
      self.dispatch.emit(@agent.InboxDiscarded(message))
    }
  }
  let recorded = match event.data {
    AgentInboxSpliced(splice) => splice.inserted
    _ => inserted
  }
  for message in recorded {
    self.dispatch.emit(@agent.InboxInserted(message))
  }
  removed
}
