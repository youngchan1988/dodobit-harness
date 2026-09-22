// Cordis event kernel: dispatch modes, listener registration, and context
// filtering.
// Ported from deepseek-harness `vendor/cordis/src/events.ts`; the dispatch
// contract exercised by the tests is the mode table in
// `docs/cordis-primer.md:15-35`.
//
// Deviations from the TS source:
// - Async is deferred (user-confirmed sync-first plan): `parallel` and
//   `serial` degrade to synchronous sequential runs, so neither can fail.
// - TS dispatches a spread `any[]`; here each bus carries one typed payload
//   `P` and one owner type `C`, which is how the per-domain listener records
//   replace TS declaration merging.
// - Listener `this` binding is gone: a listener captures what it needs, and
//   visibility is decided by the dispatch-time `filter` over the hook owner.
// - `Hook` is private and a registration is identified by id, because MoonBit
//   cannot compare closures (TS `unregister` matches on the callback).
// - `internal/listener` interception and the fiber-bound `effect()` that
//   `on()` registers through arrive with `Context`/`Fiber`; here `on()`
//   returns a plain disposer. `EventValue` will need a function-carrying
//   variant once that bail hook can return a replacement disposer.
// - `internal/dispatch` is observed through `on_dispatch` with `(mode, name)`
//   only, since its `any[]` argument list has no MoonBit analogue.

///|
/// Event dispatch strategy used by the event bus.
/// Source: `events.ts:32` `DispatchMode`.
pub(all) enum DispatchMode {
  Emit
  Parallel
  Serial
  Bail
  Waterfall
} derive(Eq, Debug)

///|
/// A listener's return value. `None` (no return at all) models JavaScript
/// `undefined`, so all three "not bailed" cases of `isBailed` stay
/// distinguishable: `None`, `Some(Null)`, and `Some(Bool(false))`.
pub(all) enum EventValue {
  Null
  Bool(Bool)
  Int(Int)
  Str(String)
} derive(Eq, Debug)

///|
/// Whether an event result should stop a bail-style dispatch.
/// Source: `events.ts:13-15` `isBailed` — everything other than `null`,
/// `false`, and `undefined` bails, so `0` and `""` count as bail values.
pub fn is_bailed(value : EventValue?) -> Bool {
  match value {
    None | Some(Null) | Some(Bool(false)) => false
    Some(_) => true
  }
}

///|
/// The no-op continuation handed to listeners of the non-waterfall modes,
/// which ignore it. Source: `events.ts` — `emit`/`bail`/`serial` call their
/// listeners without a `next` argument.
fn no_next() -> EventValue? {
  None
}

///|
/// A registered listener record.
/// Source: `events.ts:120-123` `Hook`, plus an `id` so a disposer can name
/// its registration.
priv struct Hook[P, C] {
  id : Int
  owner : C
  global : Bool
  /// Called as `(payload, next)`; `next` is `no_next` outside waterfall mode.
  callback : (P, () -> EventValue?) -> EventValue?
}

///|
/// Event bus: one listener list per event name, shared by every dispatch mode.
/// Source: `events.ts:131-319` `EventsService`.
pub struct EventBus[P, C] {
  priv hooks : Map[String, Array[Hook[P, C]]]
  priv mut next_id : Int
  priv dispatch_observers : Array[(DispatchMode, String) -> Unit]
}

///|
/// Create an empty event bus.
pub fn[P, C] EventBus::new() -> EventBus[P, C] {
  { hooks: Map([]), next_id: 0, dispatch_observers: [], }
}

///|
/// Report a dispatch to the bus observers.
/// Source: `events.ts:168-170` — the `internal/dispatch` diagnostic fires for
/// every non-internal event, before that event's listeners run.
fn[P, C] EventBus::announce(
  self : EventBus[P, C],
  mode : DispatchMode,
  name : String,
) -> Unit {
  if name.has_prefix("internal/") {
    return
  }
  for observer in self.dispatch_observers {
    observer(mode, name)
  }
}

///|
/// Observe every dispatched public event together with its mode.
/// Source: `events.ts:169` `emit('internal/dispatch', ...)`.
pub fn[P, C] EventBus::on_dispatch(
  self : EventBus[P, C],
  observer : (DispatchMode, String) -> Unit,
) -> Unit {
  self.dispatch_observers.push(observer)
}

///|
/// Resolve the listeners for one dispatch, in registration order, keeping the
/// ones visible from the dispatching context.
/// Source: `events.ts:165-175` `dispatch` — `filter` stands in for the
/// `thisArg[Context.filter]` lookup, and `global` hooks bypass it.
fn[P, C] EventBus::listeners(
  self : EventBus[P, C],
  name : String,
  filter : ((C) -> Bool)?,
) -> Array[Hook[P, C]] {
  let hooks = match self.hooks.get(name) {
    Some(hooks) => hooks
    None => ([] : Array[Hook[P, C]])
  }
  hooks.filter(fn(hook) {
    if hook.global {
      true
    } else {
      match filter {
        None => true
        Some(filter) => filter(hook.owner)
      }
    }
  })
}

///|
/// Register an event listener.
/// Source: `events.ts:288-302` `on`.
///
/// Returns a disposer that removes the listener and reports whether it was
/// still registered. `owner` is the context the registration belongs to; it is
/// only consulted when a dispatch passes a `filter`.
pub fn[P, C] EventBus::on(
  self : EventBus[P, C],
  name : String,
  listener : (P, () -> EventValue?) -> EventValue?,
  owner : C,
  prepend? : Bool = false,
  global? : Bool = false,
) -> () -> Bool {
  let id = self.next_id
  self.next_id = id + 1
  let hook : Hook[P, C] = { id, owner, global, callback: listener, }
  let hooks = match self.hooks.get(name) {
    Some(hooks) => hooks
    None => {
      let fresh : Array[Hook[P, C]] = []
      self.hooks[name] = fresh
      fresh
    }
  }
  if prepend {
    hooks.insert(0, hook)
  } else {
    hooks.push(hook)
  }
  // The disposer names the list it registered into, so disposal cannot miss it.
  fn() -> Bool { unregister(hooks, id) }
}

///|
/// Register a listener that disposes itself after its first call.
/// Source: `events.ts:312-318` `once`.
pub fn[P, C] EventBus::once(
  self : EventBus[P, C],
  name : String,
  listener : (P, () -> EventValue?) -> EventValue?,
  owner : C,
  prepend? : Bool = false,
  global? : Bool = false,
) -> () -> Bool {
  // The wrapped listener disposes its own registration; `slot` breaks the
  // cycle between the closure and the disposer it calls.
  let slot : Array[() -> Bool] = []
  let wrapped = fn(payload : P, next : () -> EventValue?) -> EventValue? {
    // Filled before any dispatch can run: registration completes first.
    if slot.get(0) is Some(dispose) {
      let _ = dispose()
    }
    listener(payload, next)
  }
  let result = self.on(name, wrapped, owner, prepend~, global~)
  slot.push(result)
  result
}

///|
/// Remove a stored listener record from one event's list, by registration id.
/// Source: `events.ts:269-275` `unregister` — `true` when it was still there.
/// The id stands in for the callback identity TS matches on.
fn[P, C] unregister(hooks : Array[Hook[P, C]], id : Int) -> Bool {
  let mut found = -1
  for index, hook in hooks {
    if found < 0 && hook.id == id {
      found = index
    }
  }
  if found < 0 {
    false
  } else {
    let _ = hooks.remove(found)
    true
  }
}

///|
/// Run every listener in registration order, ignoring return values.
fn[P, C] EventBus::run_all(
  self : EventBus[P, C],
  mode : DispatchMode,
  name : String,
  payload : P,
  filter : ((C) -> Bool)?,
) -> Unit {
  self.announce(mode, name)
  for hook in self.listeners(name, filter) {
    let _ = (hook.callback)(payload, no_next)
  }
}

///|
/// Run listeners in registration order until one returns a bail value.
fn[P, C] EventBus::run_until_bailed(
  self : EventBus[P, C],
  mode : DispatchMode,
  name : String,
  payload : P,
  filter : ((C) -> Bool)?,
) -> EventValue? {
  self.announce(mode, name)
  for hook in self.listeners(name, filter) {
    let result = (hook.callback)(payload, no_next)
    if is_bailed(result) {
      return result
    }
  }
  None
}

///|
/// Dispatch synchronously in registration order, ignoring listener return
/// values. Source: `events.ts:194-196` `emit`; mode table
/// `docs/cordis-primer.md:21`.
pub fn[P, C] EventBus::emit(
  self : EventBus[P, C],
  name : String,
  payload : P,
  filter? : (C) -> Bool,
) -> Unit {
  self.run_all(Emit, name, payload, filter)
}

///|
/// Dispatch to every listener.
/// Source: `events.ts:183-187` `parallel`; mode table
/// `docs/cordis-primer.md:23`.
///
/// Deviation (sync-first plan): TS awaits all listeners concurrently and
/// aggregates their rejections; with no async listeners this runs them in
/// registration order and cannot fail.
pub fn[P, C] EventBus::parallel(
  self : EventBus[P, C],
  name : String,
  payload : P,
  filter? : (C) -> Bool,
) -> Unit {
  self.run_all(Parallel, name, payload, filter)
}

///|
/// Dispatch in registration order, stopping at the first listener that bails.
/// Source: `events.ts:217-222` `bail`; mode table
/// `docs/cordis-primer.md:25`.
pub fn[P, C] EventBus::bail(
  self : EventBus[P, C],
  name : String,
  payload : P,
  filter? : (C) -> Bool,
) -> EventValue? {
  self.run_until_bailed(Bail, name, payload, filter)
}

///|
/// Dispatch in registration order, stopping at the first listener that bails.
/// Source: `events.ts:204-209` `serial`; mode table
/// `docs/cordis-primer.md:24`.
///
/// Deviation (sync-first plan): TS awaits each listener before running the
/// next one; with no async listeners that is exactly the `bail` loop.
pub fn[P, C] EventBus::serial(
  self : EventBus[P, C],
  name : String,
  payload : P,
  filter? : (C) -> Bool,
) -> EventValue? {
  self.run_until_bailed(Serial, name, payload, filter)
}

///|
/// Compose listeners around a final `next` callback.
/// Source: `events.ts:234-243` `waterfall`; semantics in
/// `docs/cordis-primer.md:29-35` — a listener receives `(payload, next)`,
/// calls `next()` to delegate the possibly wrapped result downstream, and
/// returns without calling it to short-circuit the rest of the chain.
///
/// Every listener receives the same stateful `next`, as in the TS original: it
/// hands out the next registration and falls back to the caller's `next` once
/// they are exhausted.
pub fn[P, C] EventBus::waterfall(
  self : EventBus[P, C],
  name : String,
  payload : P,
  next : () -> EventValue?,
  filter? : (C) -> Bool,
) -> EventValue? {
  self.announce(Waterfall, name)
  let hooks = self.listeners(name, filter)
  let mut index = 0
  // `cell` holds `chain` so the closure can pass itself as the listeners' next.
  let cell : Array[() -> EventValue?] = []
  let chain = fn() -> EventValue? {
    let current = index
    index = current + 1
    match hooks.get(current) {
      Some(hook) => (hook.callback)(payload, cell[0])
      None => next()
    }
  }
  cell.push(chain)
  chain()
}
