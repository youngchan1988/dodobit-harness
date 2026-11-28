// Session header construction, log validation, and the inherited-marker rule
// shared by Session construction and the format/import read paths.
//
// Ported from deepseek-harness `packages/core/session/src/validation.ts` (570
// lines). That file also owns the header, seed-envelope, surface-replay, and
// inherited-cut checks; in the port those live in `session.mbt`'s
// `Session::build`, which already performs them in the same order with the same
// error texts. This file adds the three entry points upstream exports from the
// module: `buildSessionHeader`, `validateSessionLog`, and
// `needsInheritedSeedMarker`. `fork-error.ts` is `SessionError`'s typed arm in
// `session.mbt` (see its header).
//
// Deviations from the TS source, all deliberate:
// - `validateSessionLog` constructs and discards a `Session` instead of running
//   the checks standalone. The TS split exists so a caller can validate a
//   stored log without allocating the object `SessionData` will own; the port
//   has no `SessionData` split and `Session::build` is the single owner of the
//   check order, so routing through it keeps one implementation of every
//   rejection. The observable contract is the one the upstream tests pin: the
//   same seeds and headers are accepted and refused with the same messages, and
//   a borrowed header/seed is never mutated (`Session::build` copies in
//   `Snapshot` mode and adopts only into its own new log in `Restored` mode).
// - `buildSessionHeader` does not validate: `Session::build` validates the
//   header it is given, exactly as the TS comment states.
// - The TS `mode` parameter is `eventState ?? 'snapshot'`; the port's
//   `event_state` is `None` for the snapshot mode and `Some(_)` for either
//   adopted state, whose two values differ only in the copy rule the port
//   cannot observe (both validate identically).

///|
/// The absent creation metadata of a bare `create()`.
fn empty_session_meta() -> SessionMetaOptions {
  {
    cwd: None,
    parent_session: None,
    created_at: None,
    is_seeded: None,
    origin: None,
    delegation_depth: None,
    agent_preset: None,
  }
}

///|
/// Build the header of a new Session: the current format version, `created_at`
/// (the current time when omitted), `is_seeded` (false when omitted), and the
/// other supplied fields. The result is not validated; Session construction
/// validates it.
/// Source: `validation.ts:549` `buildSessionHeader`.
pub fn build_session_header(
  id : SessionId,
  meta? : SessionMetaOptions,
  clock? : SessionClock,
) -> SessionHeader {
  let meta = match meta {
    Some(meta) => meta
    None => empty_session_meta()
  }
  {
    version: SESSION_FORMAT_VERSION,
    id,
    created_at: match meta.created_at {
      Some(created_at) => created_at
      None =>
        match clock {
          Some(clock) => clock()
          None => default_session_clock()
        }
    },
    cwd: meta.cwd,
    parent_session: meta.parent_session,
    is_seeded: match meta.is_seeded {
      Some(is_seeded) => is_seeded
      None => false
    },
    origin: meta.origin,
    delegation_depth: meta.delegation_depth,
    agent_preset: meta.agent_preset,
  }
}

///|
/// Whether one event is the tagged inherited marker
/// `session/end-seed { inherited: true }`.
fn is_inherited_seed_marker(event : SessionEvent?) -> Bool {
  match event {
    Some({ data: SessionEndSeed({ inherited: true, }), .. }) => true
    _ => false
  }
}

///|
/// Whether a fresh fork child must append its tagged inherited marker: the
/// header is seeded and the event at the inherited cut is not
/// `session/end-seed { inherited: true }`. A copied ancestor marker earlier in
/// the prefix does not count.
/// Source: `validation.ts:466` `needsInheritedSeedMarker`.
pub fn needs_inherited_seed_marker(
  header : SessionHeader,
  events : Array[SessionEvent],
  inherited_event_count : SessionLogOffset,
) -> Bool {
  header.is_seeded &&
  !is_inherited_seed_marker(
    if inherited_event_count.value >= 0 &&
      inherited_event_count.value < events.length() {
      Some(events[inherited_event_count.value])
    } else {
      None
    },
  )
}

///|
/// Validate a header and event log with every check that constructing a
/// Session performs, in the same order and with the same errors, without
/// publishing one.
///
/// Without `event_state` the checks match `Session::create`: events and header
/// are copied before validation. With it they match `Session::from_restore`,
/// which validates and adopts the header and leaves events uncopied. Embedded
/// Assistant streams are not replayed.
/// Source: `validation.ts:500` `validateSessionLog`.
/// @param header - header whose `id` is the Session identity.
/// @param events - seed events; omitted means no seed.
/// @param inherited_event_count - exact fork-inherited prefix length; required
///   when `header.is_seeded`.
/// @param event_state - aliasing state of adopted events; omitted for borrowed.
/// @param projections - message interpreters for plugin-owned events.
/// @throws on the first invalid header field, event envelope, sequence, surface
///   transition, or inherited cut.
pub fn validate_session_log(
  header : SessionHeader,
  events? : Array[SessionEvent],
  inherited_event_count? : SessionLogOffset,
  event_state? : SessionSeedEventState,
  projections? : Array[&SessionMessageProjection],
) -> Unit raise SessionError {
  match event_state {
    None => {
      let _ = Session::build(
        header.id,
        events,
        Some(header),
        Snapshot,
        inherited_event_count,
        projections,
        None,
      )
    }
    Some(state) => {
      // The TS raises this before the header check in `checkSessionLog`; keep
      // the message for the seeded, seed-less case.
      if header.is_seeded && events is None {
        raise Rejected("seeded session requires an explicit constructor seed")
      }
      let _ = state
      let _ = Session::build(
        header.id,
        events,
        Some(header),
        Restored,
        inherited_event_count,
        projections,
        None,
      )
    }
  }
}
