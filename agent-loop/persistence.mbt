// The optional session-persistence service seam the loop reads its restored
// history through.
//
// **This module is a local stand-in, not a port.**
// `packages/session/session-persistence` is in no stage of this chain, which is
// why `index.ts:32` cannot be ported directly: it imports a runtime *value*
// (`SessionPersistenceNotFoundError`) and `:33` imports the service interface.
// The stage-12 brief states the承接 explicitly — "以「可选服务缝」承接，不要移植
// 该包，也不要静默省略" — and this file is that seam.
//
// # What is kept, so the loop's branches stay real
//
// The TS loop treats persistence as *absent by default* and reads it at three
// places, each of which this seam reproduces exactly:
//
// - `index.ts:430` reads `sessionId === undefined ? undefined : ctx.get('sessionPersistence')`
//   and falls back to plain creation when the service is missing — the typed
//   lookup in `SessionPersistence::from_context` is that `ctx.get`, and `None`
//   is the absent service.
// - `index.ts:732` (`createStoredSession`) returns `undefined` without a
//   backend; the port returns `None`.
// - `index.ts:860` (`resume`) throws
//   `cannot resume: session persistence is not configured …`; the port raises
//   the same message through `AgentLoop::resume`.
//
// `SessionPersistenceNotFoundError` is the one *value* the loop imports. It is
// re-declared here as the suberror variant of the same name with the message
// `errors.ts:16` gives it (`session "<id>" not found`), and `restoreOrCreateConfigured`
// matches it to decide between restoring and first creation
// (`index.ts:497`). The variant set below is the subset `errors.ts` declares,
// because the loop is the only consumer this chain has.
//
// **The fork source is the loop's, not the backend's.** 0.2.3-alpha.2
// (`e50e24de40`) makes `create` take `parentSource` (the parent identity, the
// cut, and the child's complete constructor log) so a sharing backend can store
// the parent prefix by reference. The port declares that value as
// `ForkParentSource`; whether a host backend shares, copies, or rejects a
// shorter parent remains the host's contract, and the live-parent durability
// barrier is the `SessionStore::flush` in `AgentLoop::create_stored_session`.
//
// # What is dropped, and why
//
// **Cancellation.** Every TS operation takes `{ signal }`
// (`handle.ts:19`, `:36`, `:40`). The port is synchronous, so no caller can
// observe a persistence operation that is still in flight, and the signal is
// not a field here. `SessionHandleClosedError` and the other refusals survive
// as `raise` arms because they are *outcomes*, not cancellation.
//
// **The async handle surface.** `SessionHandle` is an `AsyncDisposable` with
// `read`/`append`/`flush`/`stat` returning promises (`handle.ts:59-117`). Only
// the four operations the loop actually calls are carried, synchronously, in
// the struct's function fields — the same "one struct with the live members"
// shape `agent/types.mbt` took for the same reason.

///|
/// The service name a mounted persistence backend registers itself under.
/// Source: `index.ts:32`/`:430` — the `'sessionPersistence'` context key.
pub let session_persistence_service : String = "sessionPersistence"

///|
/// Whether one handle may mutate the stored log.
/// Source: `handle.ts:71` `SessionAccess`.
pub(all) enum SessionAccess {
  Read
  Write
} derive(Eq, @debug.Debug)

///|
/// One persistence event slice returned by `SessionHandle::read`.
/// Source: `handle.ts:22-31` `SessionHandleReadResult`.
pub(all) struct SessionHandleReadResult {
  /// Whether event values are exclusively owned or shared only after deep
  /// freezing.
  event_state : @session.SessionSeedEventState
  /// Event values, in log order.
  events : Array[@session.SessionEvent]
}

///|
/// Build one read result.
pub fn SessionHandleReadResult::new(
  event_state~ : @session.SessionSeedEventState,
  events~ : Array[@session.SessionEvent],
) -> SessionHandleReadResult {
  { event_state, events, }
}

///|
/// Stable failures exposed by the persistence boundary.
/// Source: `errors.ts` — the subset of its exported classes a loop can meet.
/// The `message` rendering is the TS message verbatim in every arm.
pub(all) suberror SessionPersistenceError {
  /// The requested identity has no durable log visible to this caller.
  /// Source: `errors.ts:12-19` `SessionPersistenceNotFoundError`.
  SessionPersistenceNotFoundError(@session.SessionId)
  /// `create` targeted an identity that already exists in this backend.
  /// Source: `errors.ts:21-28` `SessionAlreadyExistsError`.
  SessionAlreadyExistsError(@session.SessionId)
  /// A write open found the session already bound to an active write handle.
  /// Source: `errors.ts:30-37` `SessionAlreadyOwnedError`.
  SessionAlreadyOwnedError(@session.SessionId)
  /// A mutation was called on a read handle.
  /// Source: `errors.ts:39-49` `SessionReadOnlyError`.
  SessionReadOnlyError(@session.SessionId, String)
  /// The handle is closed; every operation on it refuses.
  /// Source: `errors.ts:67-77` `SessionHandleClosedError`.
  SessionHandleClosedError(@session.SessionId, String)
}

///|
/// Render one persistence failure. Each arm reproduces the TS `super(...)`
/// message exactly, so `restoreOrCreateConfigured`'s "only a genuinely absent
/// stored session falls back" test reads the same either way.
pub fn SessionPersistenceError::message(
  self : SessionPersistenceError,
) -> String {
  match self {
    SessionPersistenceNotFoundError(id) =>
      "session \"" + id.value + "\" not found"
    SessionAlreadyExistsError(id) =>
      "session \"" + id.value + "\" already exists"
    SessionAlreadyOwnedError(id) =>
      "session \"" + id.value + "\" is already owned by an active write handle"
    SessionReadOnlyError(id, operation) =>
      "session \"" +
      id.value +
      "\": " +
      operation +
      " is not available on a read handle"
    SessionHandleClosedError(id, operation) =>
      "session \"" + id.value + "\": " + operation + " on a closed handle"
  }
}

///|
pub impl Show for SessionPersistenceError with fn output(self, logger) {
  logger.write_string(self.message())
}

///|
/// One open channel onto a stored session. A handle is single-owner state:
/// `read` returns a legal log prefix, a write handle reads its own successful
/// appends, and `close` is the one teardown (idempotent).
/// Source: `handle.ts:59-117` `SessionHandle`.
pub(all) struct SessionHandle {
  /// The stored session this handle addresses.
  id : @session.SessionId
  /// The immutable stored header, fixed at create/open.
  header : @session.SessionHeader
  /// Exact fork-inherited prefix length stored with the log.
  inherited_event_count : @session.SessionLogOffset
  /// Whether this handle may mutate the log.
  access : SessionAccess
  /// Read a slice of the valid contiguous logical log.
  read : (Int?, Int?) -> SessionHandleReadResult raise
  /// Append a contiguous batch continuing the current logical end.
  append : (Array[@session.SessionEvent]) -> Unit raise
  /// Force everything already appended to be durable.
  flush : () -> Unit raise
  /// The one teardown; idempotent.
  close : () -> Unit raise
}

///|
/// Build one handle from its backend operations.
/// Source: `handle.ts:59-117`.
pub fn SessionHandle::new(
  id~ : @session.SessionId,
  header~ : @session.SessionHeader,
  inherited_event_count~ : @session.SessionLogOffset,
  access~ : SessionAccess,
  read~ : (Int?, Int?) -> SessionHandleReadResult raise,
  append~ : (Array[@session.SessionEvent]) -> Unit raise,
  flush~ : () -> Unit raise,
  close~ : () -> Unit raise,
) -> SessionHandle {
  { id, header, inherited_event_count, access, read, append, flush, close, }
}

///|
/// Read a slice of the valid contiguous logical log. `offset=None` is the TS
/// `offset?: number` defaulting to `0`; `length=None` is "the rest of the log".
/// Source: `handle.ts:83`.
pub fn SessionHandle::read(
  self : SessionHandle,
  offset? : Int,
  length? : Int,
) -> SessionHandleReadResult raise {
  (self.read)(offset, length)
}

///|
/// Append a contiguous batch continuing the current logical end.
/// Source: `handle.ts:97`.
pub fn SessionHandle::append(
  self : SessionHandle,
  events : Array[@session.SessionEvent],
) -> Unit raise {
  (self.append)(events)
}

///|
/// Force everything already appended to be durable.
/// Source: `handle.ts:109`.
pub fn SessionHandle::flush(self : SessionHandle) -> Unit raise {
  (self.flush)()
}

///|
/// The one teardown; idempotent.
/// Source: `handle.ts:116`.
pub fn SessionHandle::close(self : SessionHandle) -> Unit raise {
  (self.close)()
}

///|
/// The parent a seeded fork shares its prefix with, plus the constructor log
/// the backend must store for the child.
/// Source: `index.ts:691-693` — `{ ...parentSource, events: session.snapshotEvents() }`.
///
/// Upstream's backend drains the live parent's writer before it references the
/// prefix and either shares or copies the events. The port has no backend of
/// its own, so `events` is what the loop hands it; the live-parent durability
/// barrier is the `SessionStore::flush` in `AgentLoop::create_stored_session`.
pub(all) struct ForkParentSource {
  /// Parent Session identity.
  session_id : @session.SessionId
  /// Exclusive parent prefix length within `events`.
  end_seq : @session.SessionLogOffset
  /// The child's complete constructor log, contiguous from seq 0.
  events : Array[@session.SessionEvent]
}

///|
/// Build one fork source from its facts.
pub fn ForkParentSource::new(
  session_id~ : @session.SessionId,
  end_seq~ : @session.SessionLogOffset,
  events~ : Array[@session.SessionEvent],
) -> ForkParentSource {
  { session_id, end_seq, events, }
}

///|
/// The mounted persistence backend: open/create handles by identity.
/// Source: `index.ts:434`/`:495`/`:753` — the three operations the loop calls,
/// named as `SessionPersistence` names them (`create`, `open`, `read`).
pub(all) struct SessionPersistence {
  /// Take write ownership of a fresh session's durable identity. A shared fork
  /// also receives the parent and the history to store.
  create : (
    @session.SessionHeader,
    @session.SessionLogOffset,
    ForkParentSource?,
  ) -> SessionHandle raise
  /// Open the stored log for one identity.
  open : (@session.SessionId, SessionAccess) -> SessionHandle raise
}

///|
/// Build one backend from its two entry points.
pub fn SessionPersistence::new(
  create~ : (
    @session.SessionHeader,
    @session.SessionLogOffset,
    ForkParentSource?,
  ) -> SessionHandle raise,
  open~ : (@session.SessionId, SessionAccess) -> SessionHandle raise,
) -> SessionPersistence {
  { create, open, }
}

///|
/// Take write ownership of a fresh session's durable identity.
/// Source: `index.ts:734-740` — `persistence.create(session.header, {
/// inheritedEventCount, ...parentSource ? { parentSource: stored } : {} })`,
/// with the `signal` field the seam drops.
pub fn SessionPersistence::create(
  self : SessionPersistence,
  header : @session.SessionHeader,
  inherited_event_count : @session.SessionLogOffset,
  parent_source? : ForkParentSource,
) -> SessionHandle raise {
  (self.create)(header, inherited_event_count, parent_source)
}

///|
/// Open the stored log for one identity. The loop only ever opens for write
/// (`index.ts:895`), so that is the default.
/// Source: `index.ts:895` `persistence.open(id, 'write', { signal })`.
pub fn SessionPersistence::open(
  self : SessionPersistence,
  id : @session.SessionId,
  access? : SessionAccess,
) -> SessionHandle raise {
  (self.open)(id, access.unwrap_or(Write))
}

///|
/// Resolve the backend this context holds under `sessionPersistence`, or `None`
/// when no backend is mounted. `unwrap` is the host's inverse of the `wrap` it
/// registered with, exactly as `AgentRegistry::from_context` does it.
/// Source: `index.ts:430`, `:732`, `:860` — every `ctx.get('sessionPersistence')`.
pub fn[V] SessionPersistence::from_context(
  ctx : @cordis.Context[V],
  unwrap : (V) -> SessionPersistence?,
) -> SessionPersistence? {
  match ctx.get(session_persistence_service) {
    Some(value) => unwrap(value)
    None => None
  }
}
