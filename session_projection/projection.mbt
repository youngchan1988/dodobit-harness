// `ctx.sessionProjections`: the projection unit table and its eager drive.
//
// Ported from deepseek-harness `packages/session/session-projection/src/index.ts`
// (714 lines; the contracts are in `types.mbt`, this file is `:176-714`).
// Design authority: the session-projection RFC named at `index.ts:10-11`;
// drive / cache / feed contracts: `docs/subsystems/session-projection.md`.
//
// # Deviations from the TS source, all deliberate
//
// **The type-erased layer is gone.** TS keeps an `ErasedDefinition`
// (`index.ts:140-147`) whose `state: unknown` erases the unit's `S` for the
// drive. The port's state carrier is already the JSON domain type (see
// `types.mbt`), so a registration IS a `ProjectionDefinition` and the two
// layers collapse into one.
//
// **A cell is keyed by `SessionId`, not by `Session`.** TS holds
// `WeakMap<Session, UnitCell>` (`index.ts:171`), whose key is the Session
// object's identity and whose entries the collector reclaims. MoonBit has no
// weak references, so the port follows the precedent the base-types stage set
// for `WeakMapWithValues` (`util/values.mbt`, "keys are therefore ids rather
// than object identities"): cells are keyed by the session's branded id. The
// observable difference is that two distinct `Session` values carrying the same
// id now share one cell, where TS gave each its own; every lifecycle in this
// port mints one `Session` per id — `SessionStore` refuses a second
// (`session.mbt`, `prepare`) — so no reachable state distinguishes them.
//
// **The `session/created` and `session/event` subscriptions are explicit.**
// TS extends Cordis's `Service` and subscribes in its constructor
// (`index.ts:207-223`). The port's session package owns its event feed rather
// than a context bus (`session/session.mbt` file header: "No Cordis, no
// scope — `SessionStore` is a plain constructible value"), so the registry
// takes the store it drives and subscribes through the store's own
// `on_created` / `on_event`. That also fixes the lifetime: the subscription
// lasts as long as the store, which is the lifetime TS gave it (the registry's
// `ctx.on` outlives every unit registration).
//
// **`window.listeners` is a positional table, not a `Set`.** TS adds listeners
// to a `Set` (`index.ts:201`), so registering the same function twice
// subscribes once. A MoonBit closure has no identity to deduplicate on, so each
// `on_changed` call mints a registration id and delivers once; the two agree
// except for a deliberate double-subscription of one closure, which the port
// delivers twice.
//
// **A failing listener set is not a transaction.** TS wraps each registration
// in `ctx.effect(...)` (`index.ts:273`, `:302`); the port's `Context::effect`
// body cannot raise, so the two registration-time rejections — a negative
// `stateVersion` and a same-key `stateVersion` conflict — run BEFORE the effect
// is installed. Both TS sites throw synchronously inside the constructor call
// or the effect body, which the caller sees as a throw out of `register`
// either way, so the observable contract is the same and a rejected
// registration installs nothing.
//
// **`register` reports its rejections by raising.** TS throws a plain `Error`
// from all six failure sites; the port keeps one named `ProjectionError`
// (`types.mbt`), raised from `register`, `restore`, `view_checkpoint`,
// `snapshot`, `cached_snapshot`, `hydrate` and the drive. The event drive runs
// inside the store's `session/event` listener, whose declared error is
// `SessionError`, so `on_session_event` below re-raises a drive failure under
// that type rather than dropping it.
//
// **`structuredClone` at the checkpoint boundary is `snapshot_json_value`.**
// `index.ts:403` detaches every state so a caller reaching the returned row
// cannot corrupt the watermark cache. The port uses the base-types stage's
// lossless-JSON copier, which is the same operation over the same domain
// (`util/values.mbt`), and follows its reading: a state outside the lossless
// JSON domain (a cycle, or a non-finite number) is served live instead, because
// the port cannot clone what JSON cannot carry and the unit contract forbids
// it. For every state a conforming unit produces the two are identical.

// **`register` returns a `ProjectionHandle`, not an awaitable.** rc.3's
// `5ecf33aab1` makes `register` an async acquisition that resolves to a
// `ProjectionHandle<S>` and doubles as the legacy disposer
// (`index.ts:280-345`): callers must await it before publishing consumers,
// an owner unload before the handoff rejects the registration, and an ignored
// rejection is reported asynchronously. This port has no Promise, no async
// activation window, and a synchronous registration whose rejections already
// raise (above), so the port returns the ready handle directly. The three
// async-only cases therefore have no counterpart and are not faked: there is
// no "await before publish" window to close, no "unload before return"
// rejection, and no unhandled-rejection log. What the handle itself carries
// ports exactly: `state_of` reads through the ORIGINAL unit even after
// release (a released registration's cells stay reachable through the handle,
// so it keeps folding new events on demand), and `dispose` releases one
// reference through the same idempotent effect disposer the owner fiber runs,
// so a double `dispose`, or `dispose` after the owner unloaded, decrements
// nothing further. Callers that held the old `Disposable` return value call
// `handle.dispose()`.
//
// **The deprecation warning is a `println`.** TS logs
// `sessionProjections.stateOf(...) is deprecated ...` through `ctx.logger.warn`,
// once per key per registry. The port's cordis layer has no logger service
// (`cordis/context.mbt` header), so the warning goes to standard output, once
// per key per registry, keeping the message text and the once-per-key
// deduplication. The registry-level `state_of` stays because host readers that
// predate handles still call it.
//
// **A released unit stays in the table as a predecessor.** TS keeps the
// registration with `refs === 0` after the final release, filters it out of
// every drive, restore, and client read, and serves its last cell through
// `checkpoint` so a writer that outlives its plugin keeps the state a retained
// handle advanced. Registering the key again replaces the entry with a fresh
// unit that refolds the log. The port mirrors that: every table walk skips
// `refs == 0` except `checkpoint`, whose released arm reads the cached cell and
// emits no row for a Session that has none.
//
// **`onEventChanged` is not ported.** TS's event-level change feed
// (`index.ts:487`) collects per-key changes during the drive and calls each
// listener once after it; it exists for the client frame producer, which this
// branch does not host. The per-key `onChanged` feed is unchanged.
//
// **Summary keys are an `Array[String]` cache, not a `ReadonlySet`.** TS
// derives a `Set` and hands it to the key-taking read faces as-is
// (`ProjectionKeySelection`, `index.ts:138-156`, `:503-520`). The port's key
// selection is already `Array[String]?` (see `snapshot`), so `summary_keys`
// returns a cached array: the same array reference until a registration or a
// release changes the key table, rebuilt on the next read after that. The
// stability contract upstream states for a held set holds for a held array.

///|
/// One registration's per-session cells.
///
/// `refs` exists because one unit definition already serves every session — the
/// cells are keyed by session — while registrants are per-session: an agent
/// preset mounts the same tool package once per agent, so N sessions on one
/// preset register the same key N times. Without a count the first registrant
/// would own the disposer, and its session ending would strip the projection
/// from every other live session.
/// Source: `index.ts:169-174` `Registration`.
priv struct Registration {
  def : ProjectionDefinition
  cells : Map[@session.SessionId, UnitCell]
  /// Live registrants sharing this unit. `0` marks a released predecessor: only
  /// `checkpoint` reads its cells through the registry, while a retained handle
  /// read can still advance them.
  mut refs : Int
}

///|
/// Per-session per-unit watermark and fixed live-drive view buffer.
/// Source: `index.ts:150-156` `UnitCell`.
priv struct UnitCell {
  mut state : Json
  /// Seq of the last event passed through `apply` (regardless of change).
  mut observed_seq : @session.SessionSeqCursor
  /// `[previous, current]`; the empty slots are TS's `undefined`.
  views : CellViews
}

///|
/// The two view slots. `None` means "no cached comparison", which is what
/// `undefined` means in TS and why `view_identity` treats two empty slots as
/// identical.
priv struct CellViews {
  mut previous : Json?
  mut current : Json?
}

///|
/// One change-feed registration: the listener and the id its disposer removes
/// it by (see the file header on why identity is minted rather than compared).
priv struct ListenerEntry {
  id : Int
  listener : ProjectionChangeListener
}

///|
/// The registry's mutable state, shared by every view of the service.
///
/// TS has one `SessionProjectionRegistry` instance and Cordis's tracker rewrites
/// its `ctx` per read; the port models that with `at`, which rebuilds the
/// immutable half and carries this half over BY REFERENCE — a struct with `mut`
/// fields is a reference, so a change made through one view is visible to all of
/// them, and a status a caller registers through `scope.ctx.sessionProjections`
/// is the one the provider-facing view serves.
priv struct ProjectionState {
  /// The live registrations, keyed by projection key.
  registrations : Map[String, Registration]
  /// The change feed, in registration order.
  mut listeners : Array[ListenerEntry]
  /// The next listener registration id.
  mut next_listener : Int
  /// Stable summary key array; `None` means "rebuild from registrations".
  /// Dropped whenever a registration or a final release changes the key table.
  /// Source: `index.ts:249` `summaryKeySet`.
  mut summary_keys : Array[String]?
  /// Keys whose deprecated registry-level read has already been reported.
  /// Source: `index.ts:251` `deprecatedStateOfKeys`.
  deprecated_state_of_keys : Array[String]
}

///|
/// Install an empty registry state.
fn ProjectionState::new() -> ProjectionState {
  {
    registrations: Map([]),
    listeners: [],
    next_listener: 0,
    summary_keys: None,
    deprecated_state_of_keys: [],
  }
}

///|
/// One unit registered for every session that already exists, if the session
/// started empty.
///
/// Source: `index.ts:209-219` — the `session/created` handler. The `seq !== 0`
/// guard is what keeps a seeded or restored session off the eager path: its
/// cells are built lazily over the log it was created with (or left to the
/// `restore` / `hydrate` read ladder), while a session created empty gets its
/// `init` state now, at the inherited cut the creation carried.
fn on_session_created(
  state : ProjectionState,
  session : @session.Session,
) -> Unit {
  if session.seq().value != 0 {
    return
  }
  for _, registration in state.registrations {
    if registration.refs == 0 {
      continue
    }
    if registration.cells.contains(session.id()) {
      continue
    }
    registration.cells.set(session.id(), {
      state: (registration.def.init)(
        session.header,
        session.inherited_event_count,
      ),
      observed_seq: @session.BeforeFirst,
      views: { previous: None, current: None, },
    })
  }
}

///|
/// Pass one committed event through every registered unit.
///
/// Source: `index.ts:657-704` `drive`. A unit that has not seen the event yet
/// is advanced to just before it (building from the log prefix when it has no
/// cell at all), then handed the event; a changed state computes the next client
/// view, and the change feed is notified only when that raw result differs from
/// the one before it.
fn drive(
  state : ProjectionState,
  session : @session.Session,
  event : @session.SessionEvent,
) -> Unit raise ProjectionError {
  for _, registration in state.registrations {
    if registration.refs == 0 {
      continue
    }
    let def = registration.def
    let existing = registration.cells.get(session.id())
    if existing is Some(cell) &&
      cursor_index(cell.observed_seq) >= event.seq.value {
      continue
    }
    let cell = match existing {
      Some(cell) => {
        advance_cell(def, cell, session, cursor_before_index(event.seq.value))
        cell
      }
      None => {
        // Late build mid-stream: fold history before this event (seq = log
        // index, so the prefix slice is exact), then take the normal gate.
        let built = build_cell(
          def,
          session.header,
          session.inherited_event_count,
          session.snapshot_events(
            from=offset_of(0),
            to=offset_of(event.seq.value),
          ),
        )
        registration.cells.set(session.id(), built)
        built
      }
    }
    let previous_state = cell.state
    let next = (def.apply)(previous_state, event)
    let changed = !json_identity(next, previous_state)
    cell.state = next
    cell.observed_seq = @session.At(event.seq)
    match def.wire {
      None => ()
      Some(wire) =>
        if changed {
          let views = cell.views
          views.previous = views.current
          if state.listeners.length() > 0 {
            let next_view = (wire.view)(next)
            views.current = Some(next_view)
            if !view_identity(views.previous, views.current) {
              let value = validate_view(def, wire, next_view)
              for entry in state.listeners {
                (entry.listener)(session, def.key, value, event.seq)
              }
            }
          } else {
            views.current = None
          }
        }
    }
    // An unchanged state keeps its current view as the valid comparison value
    // for the next state change.
  }
}

///|
/// Fold one unit from `init` over `events`, producing a cell watermarked at the
/// last folded event.
/// Source: `index.ts:602-612` `buildCell`.
fn build_cell(
  def : ProjectionDefinition,
  header : @session.SessionHeader,
  inherited_event_count : @session.SessionLogOffset,
  events : Array[@session.SessionEvent],
) -> UnitCell {
  let mut state = (def.init)(header, inherited_event_count)
  for event in events {
    state = (def.apply)(state, event)
  }
  {
    state,
    observed_seq: if events.length() == 0 {
      @session.BeforeFirst
    } else {
      @session.At(events[events.length() - 1].seq)
    },
    views: { previous: None, current: None, },
  }
}

///|
/// Advance one existing cell through a contiguous Session prefix.
/// Source: `index.ts:632-654` `advanceCell`.
fn advance_cell(
  def : ProjectionDefinition,
  cell : UnitCell,
  session : @session.Session,
  through : @session.SessionSeqCursor,
) -> Unit raise ProjectionError {
  let mut seq = cursor_index(cell.observed_seq) + 1
  let last = cursor_index(through)
  while seq <= last {
    let event = match session.event_at(seq_of(seq)) {
      Some(event) => event
      None =>
        raise Rejected(
          "session projection \{quoted(def.key)} cannot advance across missing seq \{seq}",
        )
    }
    if event.seq.value != seq {
      raise Rejected(
        "session projection \{quoted(def.key)} cannot advance across missing seq \{seq}",
      )
    }
    let next = (def.apply)(cell.state, event)
    if !json_identity(next, cell.state) {
      cell.views.previous = cell.views.current
      cell.views.current = None
    }
    cell.state = next
    cell.observed_seq = @session.At(event.seq)
    seq = seq + 1
  }
}

///|
/// Read (or lazily build, folding the full in-memory log) one unit's cell.
/// Source: `index.ts:614-630` `cellFor`.
fn cell_for(
  registration : Registration,
  session : @session.Session,
) -> UnitCell raise ProjectionError {
  match registration.cells.get(session.id()) {
    Some(cell) => {
      advance_cell(
        registration.def,
        cell,
        session,
        cursor_before_index(session.seq().value),
      )
      cell
    }
    None => {
      let built = build_cell(
        registration.def,
        session.header,
        session.inherited_event_count,
        session.snapshot_events(),
      )
      registration.cells.set(session.id(), built)
      built
    }
  }
}

///|
/// Materialize every registered unit cell at the Session's current cursor.
/// Source: `index.ts:597-600` `materializeCells`.
fn materialize_cells(
  state : ProjectionState,
  session : @session.Session,
) -> Unit raise ProjectionError {
  for _, registration in state.registrations {
    if registration.refs == 0 {
      continue
    }
    let _ = cell_for(registration, session)
  }
}

///|
/// Return one schema-validated wire value.
/// Source: `index.ts:706-711` `viewCell`.
fn view_cell(
  registration : Registration,
  cell : UnitCell,
) -> Json raise ProjectionError {
  match registration.def.wire {
    Some(wire) => {
      let view = (wire.view)(cell.state)
      validate_view(registration.def, wire, view)
    }
    None =>
      raise Rejected(
        "session projection \{quoted(registration.def.key)} has no wire view",
      )
  }
}

///|
/// Reject a wire payload the unit's own schema does not accept, and otherwise
/// hand it back unchanged.
///
/// TS writes `viewSchema.parse(view(state))` at each site that publishes
/// (`index.ts:349`, `:466`, `:533`, `:692`, `:710`); the port's validator only
/// accepts or rejects (see `types.mbt`), so the payload passes through.
fn validate_view(
  def : ProjectionDefinition,
  wire : ProjectionWire,
  view : Json,
) -> Json raise ProjectionError {
  match (wire.view_schema)(view) {
    Ok(_) => view
    Err(message) =>
      raise Rejected(
        "session projection \{quoted(def.key)} view rejected: \{message}",
      )
  }
}

///|
/// Remove one change-feed registration by id.
fn remove_listener(state : ProjectionState, id : Int) -> Unit {
  let kept : Array[ListenerEntry] = []
  for entry in state.listeners {
    if entry.id != id {
      kept.push(entry)
    }
  }
  state.listeners = kept
}

///|
/// `ctx.sessionProjections`: the projection unit table and its drive. The
/// service subscribes to the session store once; every committed event passes
/// every registered unit's `apply` (eager drive). A changed state reference
/// computes the next client view; the change feed is notified only when its raw
/// result changes. Cells build lazily — a unit registered after events flowed,
/// or a session older than the registry, folds `init` over the in-memory log on
/// first touch (event or read). Registration is an effect (disposer rides the
/// calling context's owner): an unloaded domain plugin's key disappears from
/// snapshots and clients read it as capability absence. Registrants sharing a
/// key share one unit and are counted; the key survives until the last one
/// unloads.
/// Source: `index.ts:199-223` `SessionProjectionRegistry`.
///
/// `V` is the host's service value type, because `ctx` is a `Context[V]`; the
/// registry cannot register itself for the same reason `ToolRuntime` cannot
/// (see its own note) — the host supplies the wrapper that puts the handle into
/// its service value.
pub struct SessionProjectionRegistry[V] {
  priv service : @cordis.Service[V]
  priv accessor : @cordis.Context[V]
  priv state : ProjectionState
}

///|
/// Create the registry and subscribe it to `store`'s creation and append feeds.
/// Source: `index.ts:203-223` — the constructor, which TS pairs with the
/// `super(ctx, 'sessionProjections')` registration; here the registration is
/// the separate `register_service` call, exactly as the port's other services
/// do it.
pub fn[V] SessionProjectionRegistry::new(
  ctx : @cordis.Context[V],
  store : @session.SessionStore,
) -> SessionProjectionRegistry[V] {
  let state = ProjectionState::new()
  let registry : SessionProjectionRegistry[V] = {
    service: @cordis.Service::new(ctx, session_projections_service),
    accessor: ctx,
    state,
  }
  store.on_created(fn(session) { on_session_created(state, session) })
  store.on_event(fn(session, event) raise @session.SessionError {
    // The store's own listener type carries `SessionError`; a drive failure is
    // re-raised under it so a contract violation is not silently contained.
    drive(state, session, event) catch {
      Rejected(message) => raise @session.SessionError::Rejected(message)
    }
  })
  registry
}

///|
/// The same registry as seen from `ctx` — the port of `ctx.sessionProjections`.
/// Source: `index.ts:207` — `super(ctx, 'sessionProjections')` plus Cordis's
/// tracker, which rebinds `this.ctx` on each read.
pub fn[V] SessionProjectionRegistry::at(
  self : SessionProjectionRegistry[V],
  ctx : @cordis.Context[V],
) -> SessionProjectionRegistry[V] {
  { service: self.service, accessor: ctx, state: self.state, }
}

///|
/// Store this handle as this context's `sessionProjections` service.
/// Source: `index.ts:208` — `super(ctx, 'sessionProjections')` registers the
/// instance through `ctx.reflect.provide`. The host supplies the wrapper that
/// puts the handle into its service value.
pub fn[V] SessionProjectionRegistry::register_service(
  self : SessionProjectionRegistry[V],
  wrap : (SessionProjectionRegistry[V]) -> V,
) -> Result[@cordis.Disposable, @cordis.RegistryError] {
  self.service.register(wrap(self))
}

///|
/// Resolve the handle this context holds under `sessionProjections`.
/// Source: `index.ts:208` with the proxy read `ctx.sessionProjections`;
/// `unwrap` is the host's inverse of the `wrap` it registered with.
pub fn[V] SessionProjectionRegistry::from_context(
  ctx : @cordis.Context[V],
  unwrap : (V) -> SessionProjectionRegistry[V]?,
) -> SessionProjectionRegistry[V]? {
  match ctx.get(session_projections_service) {
    Some(value) =>
      match unwrap(value) {
        Some(registry) => Some(registry.at(ctx))
        None => None
      }
    None => None
  }
}

///|
/// One effect-owned registration with a reader retained independently of
/// registration.
///
/// The handle holds the `Registration` it acquired, not the key: after the
/// registration leaves the live table (by `dispose` or by the owner fiber
/// unloading) the handle still folds its ORIGINAL unit over new events on
/// demand. After the final release a read also advances the released cell that
/// `checkpoint(session)` serves, until the key registers again. A later
/// registration of the same key — even at a new stateVersion — builds its own
/// registration and does not affect this reader.
/// Source: `index.ts:47-61` `ProjectionHandle`.
pub struct ProjectionHandle {
  priv registration : Registration
  priv dispose : @cordis.Disposable
}

///|
/// Read the unit's current state through this handle's original registration,
/// folding new Session events on demand. Only this unit's cell is materialized;
/// the other registered units are left untouched. The returned value is live;
/// do not mutate it.
/// Source: `index.ts:300-305` — `handle.stateOf` calling `cellFor(registration, …)`.
pub fn ProjectionHandle::state_of(
  self : ProjectionHandle,
  session : @session.Session,
) -> Json raise ProjectionError {
  cell_for(self.registration, session).state
}

///|
/// Bind a reader to one exact Session without reading state or preparing it.
/// The reader retains this unit after unregistration and owns no disposal, so
/// a writer that outlives its domain registration keeps reading — and
/// advancing — the cell `checkpoint(session)` serves.
/// Source: `index.ts:307` `handle.readerFor`.
pub fn ProjectionHandle::reader_for(
  self : ProjectionHandle,
  session : @session.Session,
) -> () -> Json raise ProjectionError {
  () => self.state_of(session)
}

///|
/// Release this registration from drives, restores, snapshots, and checkpoint
/// READS without invalidating the reader. Releases one reference; the final
/// release leaves the key as a released predecessor whose last cells
/// `checkpoint` still serves. Calling it again — or after the owner fiber
/// unloaded — is a no-op, because it runs the same idempotent effect disposer
/// the owner runs.
/// Source: `index.ts:292-295` — `handle.dispose` awaiting the effect disposer.
pub fn ProjectionHandle::dispose(self : ProjectionHandle) -> Unit {
  (self.dispose)()
}

///|
/// The summary membership of a wire block as a registration message spells it:
/// `undefined` for a host-only unit, `true` / `false` otherwise.
/// Source: `index.ts:283-285` — `String(existing.def.wire?.summary)`.
fn wire_summary_text(wire : ProjectionWire?) -> String {
  match wire {
    None => "undefined"
    Some(wire) => if wire.summary { "true" } else { "false" }
  }
}

///|
/// Register one domain's unit and return its retained reader.
/// Source: `index.ts:280-345` `register` / `acquire`. The registration is an
/// effect on the calling context's owner: disposing the owner, or calling the
/// returned handle's `dispose`, releases one reference; the final release
/// removes the key from drives, restores, and client snapshots, while
/// `checkpoint` keeps each Session's last cell of it until the key registers
/// again and the new unit refolds the log. A retained handle keeps reading
/// through — and advancing — its original unit afterwards (see
/// `ProjectionHandle`).
///
/// The three rejections run before the effect is installed; see the file
/// header. A rejected registration installs nothing and returns no handle.
pub fn[V] SessionProjectionRegistry::register(
  self : SessionProjectionRegistry[V],
  definition : ProjectionDefinition,
) -> ProjectionHandle raise ProjectionError {
  if definition.state_version < 0 {
    raise Rejected(
      "session projection \{quoted(definition.key)} stateVersion must be a non-negative integer, got \{definition.state_version}",
    )
  }
  let state = self.state
  let key = definition.key
  // The effect body runs immediately and cannot raise, so the reference is
  // acquired before the effect installs and the disposer captures it directly.
  // A released predecessor (`refs == 0`) is REPLACED rather than shared: its
  // cells stay in the table for `checkpoint`, and a retained handle keeps
  // advancing them, but the new unit starts empty and refolds the log on first
  // touch. Only a live registrant can conflict on version or summary mark.
  // Source: `index.ts:406-420`.
  let registration = match state.registrations.get(key) {
    None => {
      let created : Registration = { def: definition, cells: Map([]), refs: 1, }
      state.registrations.set(key, created)
      // A new key changes the summary key table.
      state.summary_keys = None
      created
    }
    Some(existing) =>
      if existing.refs == 0 {
        let created : Registration = {
          def: definition,
          cells: Map([]),
          refs: 1,
        }
        state.registrations.set(key, created)
        state.summary_keys = None
        created
      } else {
        if existing.def.state_version != definition.state_version {
          raise Rejected(
            "session projection key \{quoted(definition.key)} is already registered at stateVersion \{existing.def.state_version}; refusing to share it with stateVersion \{definition.state_version}",
          )
        }
        if wire_summary_text(existing.def.wire) !=
          wire_summary_text(definition.wire) {
          raise Rejected(
            "session projection key \{quoted(definition.key)} is already registered with summary=\{wire_summary_text(existing.def.wire)}; refusing to share it with summary=\{wire_summary_text(definition.wire)}",
          )
        }
        existing.refs = existing.refs + 1
        existing
      }
  }
  let dispose = self.accessor.effect(fn(scope) {
    scope.push(fn() {
      // The captured registration, not a key lookup: a handle that outlives
      // its registration must release the reference it actually acquired. The
      // final release leaves the entry as a released predecessor; only
      // `checkpoint` still reads its cells, and the next registration of this
      // key replaces it. Source: `index.ts:421-427`.
      registration.refs = registration.refs - 1
      if registration.refs == 0 {
        state.summary_keys = None
      }
    })
  })
  { registration, dispose, }
}

///|
/// Subscribe to the change feed. The registration is an effect on the calling
/// context's owner.
/// Source: `index.ts:301-309` `onChanged`.
pub fn[V] SessionProjectionRegistry::on_changed(
  self : SessionProjectionRegistry[V],
  listener : ProjectionChangeListener,
) -> @cordis.Disposable {
  let state = self.state
  let id = state.next_listener
  state.next_listener = id + 1
  self.accessor.effect(fn(scope) {
    state.listeners.push({ id, listener, })
    scope.push(fn() { remove_listener(state, id) })
  })
}

///|
/// Read a registered unit's current state after materializing every registered
/// unit at the Session cursor. Unrelated wire views are not produced. The
/// returned value is live; callers must not mutate it. A released key has no
/// value. The first read of each key logs one deprecation warning per registry.
///
/// Prefer `ProjectionHandle::state_of` from a registration you hold: it
/// materializes only the unit being read and survives release.
/// Source: `index.ts:306-320` `stateOf` — kept for callers from before
/// retained handles, with the same deprecation text.
pub fn[V] SessionProjectionRegistry::state_of(
  self : SessionProjectionRegistry[V],
  session : @session.Session,
  key : String,
) -> Json? raise ProjectionError {
  if !self.state.deprecated_state_of_keys.contains(key) {
    self.state.deprecated_state_of_keys.push(key)
    // The port has no `ctx.logger.warn`; see the file header.
    println(
      "sessionProjections.stateOf(session, \{quoted(key)}) is deprecated; read handle.stateOf(session) from an awaited registration, or use the owning domain service",
    )
  }
  match self.state.registrations.get(key) {
    None => None
    Some(registration) =>
      if registration.refs == 0 {
        None
      } else {
        materialize_cells(self.state, session)
        Some(cell_for(registration, session).state)
      }
  }
}

///|
/// One consistent cut over every registered client-visible unit for one
/// session, read from the watermark cache (missing cells fold lazily over the
/// in-memory log). Fully synchronous — every value and `as_of_seq` reflect the
/// same log position. Each value passes its unit's `view_schema` before leaving.
/// Source: `index.ts:338-352` `snapshot`.
pub fn[V] SessionProjectionRegistry::snapshot(
  self : SessionProjectionRegistry[V],
  session : @session.Session,
  keys? : Array[String],
) -> ProjectionSnapshot raise ProjectionError {
  let values : Map[String, Json] = Map([])
  for _, registration in self.state.registrations {
    if registration.refs == 0 {
      continue
    }
    if registration.def.wire is None {
      continue
    }
    match keys {
      Some(keys) => if !keys.contains(registration.def.key) { continue }
      None => ()
    }
    let cell = cell_for(registration, session)
    values[registration.def.key] = view_cell(registration, cell)
  }
  ProjectionSnapshot::new(cursor_before_index(session.seq().value), values)
}

///|
/// Read only already-materialized client-visible cells without folding history.
/// Values may trail the live Session and are therefore hints, not a complete
/// baseline. Missing cells are omitted.
/// Source: `index.ts:362-380` `cachedSnapshot`.
pub fn[V] SessionProjectionRegistry::cached_snapshot(
  self : SessionProjectionRegistry[V],
  session : @session.Session,
  keys? : Array[String],
) -> ProjectionSnapshot? raise ProjectionError {
  let values : Map[String, Json] = Map([])
  let mut as_of_seq : @session.SessionSeqCursor? = None
  for _, registration in self.state.registrations {
    if registration.refs == 0 {
      continue
    }
    if registration.def.wire is None {
      continue
    }
    match keys {
      Some(keys) => if !keys.contains(registration.def.key) { continue }
      None => ()
    }
    let cell = match registration.cells.get(session.id()) {
      None => continue
      Some(cell) => cell
    }
    values[registration.def.key] = view_cell(registration, cell)
    match as_of_seq {
      None => as_of_seq = Some(cell.observed_seq)
      Some(current) =>
        if cursor_index(cell.observed_seq) < cursor_index(current) {
          as_of_seq = Some(cell.observed_seq)
        }
    }
  }
  match as_of_seq {
    None => None
    Some(as_of_seq) => Some(ProjectionSnapshot::new(as_of_seq, values))
  }
}

///|
/// The keys a Session summary carries: every registered client-visible key
/// whose unit does not declare `summary: false`. The returned array is stable —
/// the same reference on every call — until a registration or its final
/// release changes the key table, so a consumer may hold it across rows. Pass
/// it to a key-taking read face such as `cached_snapshot(session, keys~)` or
/// `view_checkpoint(rows, keys~)`; do not mutate it.
/// Source: `index.ts:503-520` `summaryKeys` / `deriveSummaryKeys`.
pub fn[V] SessionProjectionRegistry::summary_keys(
  self : SessionProjectionRegistry[V],
) -> Array[String] {
  match self.state.summary_keys {
    Some(keys) => keys
    None => {
      let keys : Array[String] = []
      for _, registration in self.state.registrations {
        if registration.refs == 0 {
          continue
        }
        match registration.def.wire {
          Some(wire) => if wire.summary { keys.push(registration.def.key) }
          None => ()
        }
      }
      self.state.summary_keys = Some(keys)
      keys
    }
  }
}

///|
/// State-level checkpoint of every registered unit for one session, read from
/// the watermark cache (missing cells fold lazily over the in-memory log).
/// This is the write side of the persisted projection cache: the returned rows
/// are the `(key → {ver, seq, val})` part of the durable
/// `(sessionId, key, ver, seq, val)` rows. Every `val` is a DETACHED copy —
/// never the live cell reference: the watermark cache is this registry's
/// authoritative mutable state, and a caller reaching the live reference could
/// corrupt every subsequent snapshot and frame through it.
/// Source: `index.ts:396-407` `checkpoint`.
pub fn[V] SessionProjectionRegistry::checkpoint(
  self : SessionProjectionRegistry[V],
  session : @session.Session,
) -> ProjectionCheckpoint raise ProjectionError {
  let rows : ProjectionCheckpoint = Map([])
  for _, registration in self.state.registrations {
    // A released unit contributes the Session's LAST cell: the registry no
    // longer advances it, while a retained handle read still advances it
    // forward, so a writer running after a plugin unloads keeps that unit's
    // latest state. A Session with no cell of the released unit gets no row.
    // Source: `index.ts:604-616`.
    let cell = if registration.refs == 0 {
      match registration.cells.get(session.id()) {
        None => continue
        Some(cell) => cell
      }
    } else {
      cell_for(registration, session)
    }
    rows[registration.def.key] = ProjectionCheckpointRow::new(
      registration.def.state_version,
      cell.observed_seq,
      // The unit contract makes the clone total; see the file header for the
      // state the lossless-JSON copier refuses.
      match @util.snapshot_json_value(cell.state) {
        Some(detached) => detached
        None => cell.state
      },
    )
  }
  rows
}

///|
/// The stored seq a `restore` tail read over `checkpoint` must start at: one
/// event BELOW the lowest usable watermark (a row is usable when its `ver`
/// matches the live unit's `state_version`; an absent or mismatched row pulls
/// the floor to `0` — that key must refold the full log). The one-below anchor
/// is load-bearing: the tail then proves how far the stored log still extends,
/// so `restore` can detect a log that shrank below a row's watermark
/// (crash-repair truncation) instead of serving the stale row as current.
/// Source: `index.ts:425-435` `restoreFloor`. `None` when no unit is
/// registered, because `restore` would serve empty values regardless.
pub fn[V] SessionProjectionRegistry::restore_floor(
  self : SessionProjectionRegistry[V],
  checkpoint : ProjectionCheckpoint,
) -> @session.SessionLogOffset? {
  let mut floor : Int? = None
  for _, registration in self.state.registrations {
    if registration.refs == 0 {
      continue
    }
    let need = match checkpoint.get(registration.def.key) {
      Some(row) =>
        if row.ver == registration.def.state_version {
          let value = cursor_index(row.seq) + 1
          if value > 0 {
            value
          } else {
            0
          }
        } else {
          0
        }
      None => 0
    }
    floor = match floor {
      None => Some(need)
      Some(current) => if need < current { Some(need) } else { Some(current) }
    }
  }
  match floor {
    None => None
    Some(value) => Some(offset_of(if value - 1 > 0 { value - 1 } else { 0 }))
  }
}

///|
/// View a checkpoint's rows without any log read: for every registered
/// client-visible unit whose row's `ver` matches, serve the schema-validated
/// `view` of the schema-validated stored state; mismatched, malformed, or
/// absent rows leave their key absent (a cold or listing consumer treats it as
/// not-yet-available and a fuller read path refolds it). The zero-I/O rung of
/// the read ladder — values are as stale as their rows, never wrong.
/// Source: `index.ts:448-469` `viewCheckpoint`.
pub fn[V] SessionProjectionRegistry::view_checkpoint(
  self : SessionProjectionRegistry[V],
  checkpoint : ProjectionCheckpoint,
  keys? : Array[String],
) -> Map[String, Json] raise ProjectionError {
  let values : Map[String, Json] = Map([])
  for _, registration in self.state.registrations {
    if registration.refs == 0 {
      continue
    }
    let def = registration.def
    let wire = match def.wire {
      None => continue
      Some(wire) => wire
    }
    match keys {
      Some(keys) => if !keys.contains(def.key) { continue }
      None => ()
    }
    let row = match checkpoint.get(def.key) {
      None => continue
      Some(row) => row
    }
    if row.ver != def.state_version {
      continue
    }
    // A stored state the unit no longer accepts leaves the key absent rather
    // than failing the listing; only the wire payload is a boundary error.
    match (def.state_schema)(row.val) {
      Err(_) => continue
      Ok(_) => ()
    }
    values[def.key] = validate_view(def, wire, (wire.view)(row.val))
  }
  values
}

///|
/// Cold read: fold every registered unit over a stored log suffix, seeding each
/// from its checkpoint row when usable — the one read recipe (cached state +
/// forward tail replay + `view`) applied without a live `Session`.
///
/// Call with the stored events at or past `restore_floor(checkpoint)` and that
/// same floor as `base_seq`; the floor's one-below anchor makes the supplied end
/// honest, so a shrunk log is detected here. A row is usable iff its `ver`
/// matches the live unit's `state_version`, it does not predate `base_seq`
/// (`seq >= base_seq - 1`), and it does not claim events past the supplied end
/// (`seq <= end_seq`); an unusable row is discarded and its key refolds from
/// `init` — which is only sound over the full log, so a discarded row with
/// `base_seq > 0` raises (the caller re-reads from seq 0).
/// Source: `index.ts:495-540` `restore`.
pub fn[V] SessionProjectionRegistry::restore(
  self : SessionProjectionRegistry[V],
  checkpoint : ProjectionCheckpoint,
  events : Array[@session.SessionEvent],
  base_seq : @session.SessionLogOffset,
  header : @session.SessionHeader,
  inherited_event_count : @session.SessionLogOffset,
) -> ProjectionRestore raise ProjectionError {
  let final_event = events.length() - 1
  let end_seq : @session.SessionSeqCursor = if events.length() == 0 {
    cursor_before_index(base_seq.value)
  } else {
    @session.At(events[final_event].seq)
  }
  let before_base = cursor_before_index(base_seq.value)
  let values : Map[String, Json] = Map([])
  let refreshed : ProjectionCheckpoint = Map([])
  for _, registration in self.state.registrations {
    if registration.refs == 0 {
      continue
    }
    let def = registration.def
    let row = checkpoint.get(def.key)
    let usable = match row {
      None => false
      Some(row) =>
        row.ver == def.state_version &&
        cursor_index(row.seq) >= cursor_index(before_base) &&
        cursor_index(row.seq) <= cursor_index(end_seq)
    }
    if !usable && base_seq.value > 0 {
      raise Rejected(
        "session projection \{quoted(def.key)} cannot restore from seq \{base_seq.value}: its checkpoint row is missing, version-mismatched, or beyond the supplied log end; re-read from seq 0",
      )
    }
    let mut state = match (usable, row) {
      (false, _) => (def.init)(header, inherited_event_count)
      (true, Some(row)) =>
        match (def.state_schema)(row.val) {
          Ok(_) => row.val
          Err(message) =>
            raise Rejected(
              "session projection \{quoted(def.key)} state rejected: \{message}",
            )
        }
      (true, None) => (def.init)(header, inherited_event_count)
    }
    let from = match (usable, row) {
      (true, Some(row)) => cursor_index(row.seq)
      _ => cursor_index(before_base)
    }
    let mut index = from - base_seq.value + 1
    while index < events.length() {
      let event = events[index]
      let expected = base_seq.value + index
      if event.seq.value != expected {
        raise Rejected(
          "session projection \{quoted(def.key)} cannot restore across missing seq \{expected}",
        )
      }
      state = (def.apply)(state, event)
      index = index + 1
    }
    match def.wire {
      None => ()
      Some(wire) =>
        values[def.key] = validate_view(def, wire, (wire.view)(state))
    }
    refreshed[def.key] = ProjectionCheckpointRow::new(
      def.state_version,
      end_seq,
      state,
    )
  }
  ProjectionRestore::new(ProjectionSnapshot::new(end_seq, values), refreshed)
}

///|
/// Restore an exact cut and install its states on the supplied prepared
/// Session. A later publication reuses these cells; ordinary live reads and
/// event drive advance any constructor-owned suffix exactly once.
/// Source: `index.ts:552-595` `hydrate`.
pub fn[V] SessionProjectionRegistry::hydrate(
  self : SessionProjectionRegistry[V],
  session : @session.Session,
  checkpoint : ProjectionCheckpoint,
  events : Array[@session.SessionEvent],
  base_seq : @session.SessionLogOffset,
) -> ProjectionSnapshot raise ProjectionError {
  let final_event = events.length() - 1
  let end_seq : @session.SessionSeqCursor = if events.length() == 0 {
    cursor_before_index(base_seq.value)
  } else {
    @session.At(events[final_event].seq)
  }
  let mut complete = true
  for _, registration in self.state.registrations {
    if registration.refs == 0 {
      continue
    }
    match registration.cells.get(session.id()) {
      None => {
        complete = false
        break
      }
      Some(cell) =>
        if cursor_index(cell.observed_seq) != cursor_index(end_seq) {
          complete = false
          break
        }
    }
  }
  if complete {
    let values : Map[String, Json] = Map([])
    for _, registration in self.state.registrations {
      if registration.refs == 0 {
        continue
      }
      if registration.def.wire is None {
        continue
      }
      match registration.cells.get(session.id()) {
        None => ()
        Some(cell) =>
          values[registration.def.key] = view_cell(registration, cell)
      }
    }
    return ProjectionSnapshot::new(end_seq, values)
  }
  let restored = self.restore(
    checkpoint,
    events,
    base_seq,
    session.header,
    session.inherited_event_count,
  )
  for _, registration in self.state.registrations {
    if registration.refs == 0 {
      continue
    }
    let row = match restored.checkpoint.get(registration.def.key) {
      None => continue
      Some(row) => row
    }
    match registration.cells.get(session.id()) {
      Some(current) =>
        if cursor_index(current.observed_seq) > cursor_index(row.seq) {
          continue
        }
      None => ()
    }
    registration.cells.set(session.id(), {
      state: row.val,
      observed_seq: row.seq,
      views: { previous: None, current: None, },
    })
  }
  restored.snapshot
}
