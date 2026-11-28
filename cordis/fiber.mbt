// Cordis fiber: the lifecycle of one mounted plugin instance — its state
// machine, its disposal stack, and the dependency wait that decides whether it
// is running at all.
//
// Ported from deepseek-harness `vendor/cordis/src/fiber.ts` (754 lines), plus
// the plugin half of `vendor/cordis/src/registry.ts` (`Plugin`, `Plugin.Runtime`
// and `RegistryService`, lines 91-337). The registry half lands here because it
// constructs fibers.
//
// Deviations from the TS source:
// - Sync-first (user-confirmed plan). Every `await` checkpoint, the
//   `setupBarrier` / `disposalTask` promise bookkeeping, the `AsyncDisposable`
//   wrapper and `effectInertia` collapse into direct calls: a fiber has reached
//   its settled state by the time `plugin()` or `dispose()` returns, so
//   `Fiber::await_result` is a read of the recorded error rather than a
//   suspension point. The in-flight-transition guard survives as `Fiber::busy`,
//   because it is a semantic guard and not an artefact of `await`: an epoch
//   written while a transition runs is recorded but does not start a second one
//   (`fiber.ts:629`).
// - A plugin body registers teardown by calling `ctx.effect`, and its callback
//   returns `Unit`. TS's `_execute` (`fiber.ts:356-400`) also accepts a disposer,
//   a promise, an iterable or an async iterable returned from the body, and
//   rejects anything else with `TypeError('Invalid effect')`; none of those
//   shapes exist for a `Unit`-returning callback, so that branch and its error
//   are not ported.
// - The three plugin shapes (`fiber.ts:251-260` constructor branch, `registry.ts:8-10`
//   `isApplicable`) collapse into one record. TS keys a plugin runtime by the
//   callback's identity and accepts a function, a class or an `{ apply }`
//   object; a MoonBit value cannot be compared, so one `Plugin` record *is* one
//   plugin identity, and the invalid-plugin error of `registry.ts:319` is
//   unrepresentable.
// - `Fiber::uid` is the owner id of the fiber's context (`context.mbt`), not a
//   registry counter: both exist only to be unique per fiber, and the epoch
//   string that `_refresh` builds (`fiber.ts:614-622`) is the only reader.
// - The `internal/plugin`, `internal/status` and `internal/service` events
//   become `PluginRegistry::on_event` / `on_service` observers. Stage 1's buses
//   are per-domain typed records, and a fiber-carrying event would need a bus
//   typed by `Fiber`.
// - `ctx.logger.error` (`fiber.ts:126`, `:661`, `:684`) has no counterpart: a
//   swallowed teardown failure is reported through the `Failed` state and the
//   recorded error, and a teardown that raises propagates to the caller of
//   `dispose` instead of being logged and dropped.
// - Effect labels, `EffectMeta` and `getEffects()` (`fiber.ts:96-101`, `:563-572`)
//   are not ported: the diagnostics tree hangs off the `symbols.effect` metadata
//   key a disposer carries, and a MoonBit closure carries no such key.
// - `DisposableList` (`utils.ts:5-40`) is replaced by `Array` plus removal by
//   owner id: its O(1) delete-by-value and its reversal on `clear()` exist to
//   support removal-by-identity, which no ported call site needs once effect
//   ownership transfer is dropped (see below).
// - Nested-effect ownership transfer (`fiber.ts:450` `this._disposables.delete`)
//   is dropped: a disposer here is single-shot and idempotent, so a nested effect
//   reached through both the outer effect and the fiber's stack is torn down once
//   and re-run as a no-op. Only the order among *sibling* effects is observable,
//   and that order is preserved.
// - `ValidationError` / `CordisError` become `FiberError` values in `Result`,
//   per the plan's `extends Error` -> `enum` + `Result` mapping. A plugin body
//   that raises is caught and recorded as `Startup`; `abort` is a panic rather
//   than a catchable error and still crashes the run, where TS would record the
//   thrown value.
// - `internal/config` / `internal/update` waterfalls (`fiber.ts:642`, `:748`)
//   are not ported: the port's `Context` carries no event bus, so config
//   resolution and the update hook are the direct calls below.
// - The config accessors of `e199aa1bc7` are ported as `Fiber::raw_config` /
//   `Fiber::set_raw_config` and the public `Fiber::resolve_config`.
//   `effectiveConfig` is `Fiber::config`, since a MoonBit private field already
//   needs an accessor. `resolveConfig` validates only (no waterfall hooks), and
//   `restart` / `update` need no wrapper delegation because the registry has no
//   wrapper layer: `PluginRegistry::plugin` returns the canonical fiber itself
//   (`f2f563c681`).
// - `Fiber::config` starts as the raw input at mount, so it is defined before
//   the first activation; TS's `effectiveConfig` is `undefined` until then.
// - rc.12's `update()` resolves the candidate before it replaces anything, so a
//   rejected config leaves both the raw input and the running config untouched;
//   the port keeps that order. The `internal/commit` persistence notification
//   and the pending-restart publish guard have no counterpart: there is no
//   persistence hook and no update waterfall a listener could veto.
// - rc.12 makes a dependency change while the fiber is `FAILED` a no-op
//   (`fiber.ts:655-656`): only `update()`, which clears the error, recovers it.
//   The port adds the same guard at the top of `set_epoch`.
// - rc.12 notifies a provider's dependents as it leaves `ACTIVE`, before its own
//   effects are disposed, and keeps the provision registered until the
//   dependents finish (`fiber.ts:609-623`, `:734-770`). The port notifies at
//   the same point; the wait is unnecessary because a dependent's teardown runs
//   synchronously inside `notify`. The `committed` per-fiber snapshot and
//   `Impl.dependents` bookkeeping are not ported — service reads go through
//   `Context::get` rather than a proxy carrying the reader's committed view, so
//   a dependent's teardown still sees a provider in `UNLOADING` as unavailable.
// - `Impl.uid` and the revision-prefixed epoch of rc.11 (`fiber.ts:639-643`)
//   are not ported: the epoch keeps naming the providing owner. A re-provision
//   necessarily withdraws the old implementation first, and that notification
//   already drives the dependent's transition, so a separate provision identity
//   has no observable effect without the unported committed view.

///|
/// Lifecycle state of one plugin instance.
/// Source: `fiber.ts:147-154` `FiberState`.
///
/// `PENDING` — waiting for required services; `LOADING` — the plugin callback
/// is running; `ACTIVE` — loaded and providing; `FAILED` — the callback or its
/// config raised; `UNLOADING` — disposers are running; `DISPOSED` — the fiber
/// was removed and cannot restart.
pub(all) enum FiberState {
  Pending
  Loading
  Active
  Failed
  Unloading
  Disposed
} derive(Eq, Debug)

///|
/// Errors the fiber lifecycle reports.
/// Source: `fiber.ts:19-36` `ValidationError` and `fiber.ts:157-174`
/// `CordisError`, both mapped to values in `Result` rather than thrown.
pub(all) enum FiberError {
  /// `cannot create effect on inactive context` — `fiber.ts:171-173`,
  /// `CordisError.Code.INACTIVE_EFFECT`. Raised by `effect`, `restart` and
  /// `update` on a fiber whose uid has been cleared, and by `effect` while the
  /// fiber is `UNLOADING`.
  InactiveEffect
  /// `invalid config:` followed by one line per schema issue —
  /// `fiber.ts:27-35`. `resolve_config` and `update` report the issues
  /// themselves; the message assembly stays with the caller.
  ConfigIssues(Array[String])
  /// The plugin callback raised. `fiber.ts:659-664` records the thrown reason,
  /// fails the fiber and rethrows it from `await()`; the port keeps its
  /// rendered message.
  Startup(String)
} derive(Eq, Debug)

///|
/// What happened to a fiber, for observers that used to listen on the
/// `internal/plugin` and `internal/status` events.
/// Source: `fiber.ts:302` (`internal/plugin` on mount), `fiber.ts:120-137`
/// (`internal/plugin` on disposal) and `fiber.ts:586` (`internal/status`).
pub(all) enum FiberEvent {
  /// The fiber was published, before its dependencies were resolved.
  Mounted
  /// The fiber left `Active` for `next`.
  StatusChanged(FiberState)
  /// The fiber was detached from its runtime and is unloading.
  Disposed
} derive(Eq, Debug)

///|
/// The sentinel epoch of a fiber whose required services are not all available.
/// Source: `fiber.ts:176` `INACTIVE`.
let inactive_epoch : String = "__INACTIVE__"

///|
/// A plugin: the callback its fibers run, the services it requires, and the
/// validator applied to its config before it starts.
/// Source: `registry.ts:92-146` `Plugin` / `Plugin.Runtime`. TS keeps the
/// display name, the schema and the dependency declaration on the plugin
/// *shape* and the fibers on the runtime; here one record carries both, because
/// the record is the runtime's identity key.
pub struct Plugin[V] {
  /// Identity key of this plugin's runtime. TS uses the callback function
  /// itself (`registry.ts:322` `this._internal.get(callback)`); a MoonBit
  /// closure cannot be compared, so `Plugin::new` mints one id per record.
  priv id : Int
  priv name : String
  priv inject : Inject
  priv validate : (Config) -> Result[Config, Array[String]]
  priv callback : (Context[V], Config) -> Unit raise
}

///|
/// The next plugin identity.
let plugin_counter : Ref[Int] = { val: 0, }

///|
/// Build a plugin.
/// Source: `registry.ts:322-328` — TS reads `plugin.name`, `plugin.inject` and
/// `plugin.Config` off the shape and turns a name of `"apply"` into no name at
/// all, since that is the method name of the object form rather than a display
/// label.
///
/// `validate` is the port's stand-in for the standard-schema validator: it
/// returns the normalized config, or the issues that reject it.
pub fn[V] Plugin::new(
  name : String,
  callback : (Context[V], Config) -> Unit raise,
  inject? : Inject = Inject::Names([]),
  validate? : (Config) -> Result[Config, Array[String]] = default_validate,
) -> Plugin[V] {
  plugin_counter.val = plugin_counter.val + 1
  { id: plugin_counter.val, name, inject, validate, callback, }
}

///|
/// The validator of a plugin that declares no schema: the config passes through
/// unchanged.
/// Source: `fiber.ts:51` — `if (!runtime.Config) return config`.
fn default_validate(config : Config) -> Result[Config, Array[String]] {
  Ok(config)
}

///|
/// The fibers of one plugin callback.
/// Source: `registry.ts:135-145` `Plugin.Runtime` — TS's `DisposableList<Fiber>`
/// is the `fibers` array here; removal is by owner id.
priv struct Runtime[V] {
  plugin : Plugin[V]
  fibers : Array[Fiber[V]]
}

///|
/// The plugin registry: which plugin callbacks are registered, which fibers each
/// has mounted, and who is watching.
/// Source: `registry.ts:195-337` `RegistryService`, with `_internal` flattened
/// to the runtime array below and `counter` folded into the owner id source.
pub struct PluginRegistry[V] {
  priv runtimes : Array[Runtime[V]]
  priv event_observers : Array[(Fiber[V], FiberEvent) -> Unit]
  priv service_observers : Array[(String) -> Unit]
}

///|
/// Create an empty registry.
pub fn[V] PluginRegistry::new() -> PluginRegistry[V] {
  { runtimes: [], event_observers: [], service_observers: [], }
}

///|
/// Observe every fiber lifecycle change.
/// Source: `fiber.ts:302`, `fiber.ts:586` and `fiber.ts:120-137` — the
/// `internal/plugin` and `internal/status` emissions.
pub fn[V] PluginRegistry::on_event(
  self : PluginRegistry[V],
  observer : (Fiber[V], FiberEvent) -> Unit,
) -> Unit {
  self.event_observers.push(observer)
}

///|
/// Observe every service registration change by name.
/// Source: `reflect.ts:330-334` — `emit('internal/service', name, value)`.
pub fn[V] PluginRegistry::on_service(
  self : PluginRegistry[V],
  observer : (String) -> Unit,
) -> Unit {
  self.service_observers.push(observer)
}

///|
/// How many plugin callbacks are registered.
/// Source: `registry.ts:211-213` `size`.
pub fn[V] PluginRegistry::size(self : PluginRegistry[V]) -> Int {
  self.runtimes.length()
}

///|
/// Every live fiber, in mount order.
/// Source: `registry.ts:316-317` — `notify` walks `registry.values()` and then
/// each runtime's fibers; the tutorial's `diagnose.ts` walks the same two levels
/// to report `PENDING` plugins (`docs/cordis-tutorial/06-composition-and-hmr.md:73-80`).
pub fn[V] PluginRegistry::fibers(self : PluginRegistry[V]) -> Array[Fiber[V]] {
  let fibers : Array[Fiber[V]] = []
  for runtime in self.runtimes {
    for fiber in runtime.fibers {
      fibers.push(fiber)
    }
  }
  fibers
}

///|
/// Mount `plugin` in `ctx` and return its fiber.
/// Source: `registry.ts:316-336` `plugin` — the runtime is created on first use
/// and reused afterwards, so every fiber of one plugin shares its name, schema
/// and dependency declaration.
///
/// Fails with `InactiveEffect` when `ctx` is already disposed
/// (`registry.ts:320`). A config or startup failure does not fail this call: it
/// lands in the fiber, which reports it from `Fiber::await_result`
/// (`fiber.ts:704-710`).
pub fn[V] PluginRegistry::plugin(
  self : PluginRegistry[V],
  ctx : Context[V],
  plugin : Plugin[V],
  config? : Config = Config::empty(),
) -> Result[Fiber[V], FiberError] {
  if !ctx.owner_live() {
    return Err(InactiveEffect)
  }
  let runtime = self.runtime_for(plugin)
  Ok(Fiber::mount(ctx, plugin, runtime, config))
}

///|
/// Mount a callback that only runs once `inject` is satisfied.
/// Source: `registry.ts:300-302` `inject` — shorthand for
/// `plugin({ inject, apply: callback, name: callback.name })`.
pub fn[V] PluginRegistry::inject(
  self : PluginRegistry[V],
  ctx : Context[V],
  inject : Inject,
  callback : (Context[V], Config) -> Unit raise,
  name? : String = "",
) -> Result[Fiber[V], FiberError] {
  let plugin : Plugin[V] = Plugin::new(name, callback, inject~)
  self.plugin(ctx, plugin)
}

///|
/// Dispose every fiber of `plugin` and drop its runtime.
/// Source: `registry.ts:258-267` `delete` — the runtime is removed first, so a
/// fiber that unloads during the sweep does not try to remove itself again.
/// Returns whether a runtime was registered.
pub fn[V] PluginRegistry::delete(
  self : PluginRegistry[V],
  plugin : Plugin[V],
) -> Bool {
  match self.index_of(plugin) {
    None => false
    Some(index) => {
      let runtime = self.runtimes[index]
      let _ = self.runtimes.remove(index)
      for fiber in runtime.fibers {
        fiber.teardown()
      }
      true
    }
  }
}

///|
/// The runtime of `plugin`, created on first use.
/// Source: `registry.ts:322-328`.
fn[V] PluginRegistry::runtime_for(
  self : PluginRegistry[V],
  plugin : Plugin[V],
) -> Runtime[V] {
  match self.index_of(plugin) {
    Some(index) => self.runtimes[index]
    None => {
      let runtime : Runtime[V] = { plugin, fibers: [], }
      self.runtimes.push(runtime)
      runtime
    }
  }
}

///|
/// Where `plugin`'s runtime sits, by plugin identity.
/// Source: `registry.ts:322` — `this._internal.get(callback)`.
fn[V] PluginRegistry::index_of(
  self : PluginRegistry[V],
  plugin : Plugin[V],
) -> Int? {
  for index, runtime in self.runtimes {
    if runtime.plugin.id == plugin.id {
      return Some(index)
    }
  }
  None
}

///|
/// Detach `fiber` from `plugin`'s runtime, dropping the runtime once its last
/// fiber is gone.
/// Source: `fiber.ts:270-275` — the disposer removes the fiber from
/// `runtime.fibers` and deletes the runtime when it empties.
fn[V] PluginRegistry::detach(
  self : PluginRegistry[V],
  plugin : Plugin[V],
  uid : Int,
) -> Unit {
  match self.index_of(plugin) {
    None => ()
    Some(index) => {
      let runtime = self.runtimes[index]
      let kept : Array[Fiber[V]] = []
      for fiber in runtime.fibers {
        if fiber.owner_id() != uid {
          kept.push(fiber)
        }
      }
      runtime.fibers.clear()
      for fiber in kept {
        runtime.fibers.push(fiber)
      }
      if runtime.fibers.length() == 0 {
        let _ = self.runtimes.remove(index)
      }
    }
  }
}

///|
/// Re-evaluate every fiber that requires one of `names`, then report the change.
/// Source: `reflect.ts:307-336` `notify` — a fiber whose dependency state moved
/// re-checks each named dependency and refreshes its epoch, which is what makes
/// it load or unload. `source` is the context the change came from; the default
/// filter keeps a notification inside the isolation scope the name resolves to.
fn[V] PluginRegistry::notify(
  self : PluginRegistry[V],
  names : Array[String],
  source : Context[V],
) -> Unit {
  // Iterate a snapshot: a fiber that unloads here detaches itself, and its
  // dependents' disposers can call back into `notify`.
  for fiber in self.fibers() {
    let mut has_update = false
    for name in names {
      if !fiber.injects(name) {
        continue
      }
      if !fiber.ctx.same_scope(source, name) {
        continue
      }
      has_update = true
      fiber.check_impl(name)
    }
    if has_update {
      fiber.refresh()
    }
  }
  for name in names {
    for observer in self.service_observers {
      observer(name)
    }
  }
}

///|
/// Report a fiber lifecycle change.
fn[V] PluginRegistry::emit_event(
  self : PluginRegistry[V],
  fiber : Fiber[V],
  event : FiberEvent,
) -> Unit {
  for observer in self.event_observers {
    observer(fiber, event)
  }
}

///|
/// One mounted plugin instance.
/// Source: `fiber.ts:184-754` `Fiber` — the state, the config, the dependency
/// epoch and the plugin callback's context.
pub struct Fiber[V] {
  priv owner : Owner
  priv ctx : Context[V]
  priv registry : PluginRegistry[V]
  priv plugin : Plugin[V]
  /// The raw config, re-resolved before each activation. `fiber.ts:192`.
  priv raw_config : Ref[Config]
  /// The validated config. `fiber.ts:190`.
  priv config : Ref[Config]
  /// The failure that put the fiber in `FAILED`, cleared on a successful load.
  /// `fiber.ts:208`.
  priv error : Ref[FiberError?]
  /// The dependency epoch: `inactive_epoch` while a required service is
  /// missing, otherwise the providing fibers' uids. `fiber.ts:209-210`.
  priv epoch : Ref[String]
  /// Required services currently satisfied, kept up to date by `check_impl`.
  /// `fiber.ts:210` `_store`.
  priv checked : Map[String, Impl[V]]
  /// The satisfied dependencies as of the last activation, or `None` when the
  /// fiber is not loaded. `fiber.ts:198` `store`.
  priv store : Ref[Map[String, Impl[V]]?]
  /// `FiberState`; `None` once disposed. `fiber.ts:185` `uid`.
  priv uid : Ref[Int?]
  /// Whether a load or unload transition is running right now.
  /// Source: `fiber.ts:200` `inertia` — the epoch is still written while a
  /// transition is in flight (`fiber.ts:628`), but the transition it implies is
  /// left to the one already running, which re-reads the epoch when it finishes.
  priv busy : Ref[Bool]
  /// The same `Ref` as `owner.state`, so the state a `Context` reports for its
  /// services and the state this fiber reports are one value.
  priv state : Ref[FiberState]
}

///|
/// Mount a plugin callback in `parent`, register its teardown on the parent's
/// disposal stack, and resolve its dependencies.
/// Source: `fiber.ts:222-333` — the constructor.
fn[V] Fiber::mount(
  parent : Context[V],
  plugin : Plugin[V],
  runtime : Runtime[V],
  config : Config,
) -> Fiber[V] {
  let owner = Owner::plugin(plugin.name)
  // `fiber.ts:238-245` + `service.ts:99-112`: the declaration's object-form
  // configs are carried by the fiber's own context as *inject metadata*, which
  // resolves at the lowest precedence — an ancestor `ctx.intercept()` overrides
  // it. rc.12 moved this off the intercept chain for exactly that reason.
  let inject_configs : Map[String, Config] = Map([])
  for entry in plugin.inject.resolve() {
    match entry.1 {
      Some(config) => inject_configs[entry.0] = config
      None => ()
    }
  }
  let ctx = parent.extend_owned(owner, inject_configs)
  let fiber : Fiber[V] = {
    owner,
    ctx,
    registry: parent.registry(),
    plugin,
    raw_config: { val: config, },
    config: { val: config, },
    error: { val: None, },
    epoch: { val: inactive_epoch, },
    checked: Map([]),
    store: { val: None, },
    uid: { val: Some(owner.id), },
    busy: { val: false, },
    // `Owner::plugin` already starts at `PENDING`; sharing the `Ref` keeps
    // `ctx.state()` and `fiber.state()` in step, which is what makes a
    // provided service invisible until its fiber is `ACTIVE`.
    state: owner.state,
  }
  // `fiber.ts:265-297`: the mount is itself an effect of the parent, so a child
  // is unloaded with its parent. The child is published to the runtime first, so
  // a reentrant unload sees it.
  runtime.fibers.push(fiber)
  parent.push_disposer(fn() { fiber.teardown() })
  // `fiber.ts:299-308`: publish before resolving dependencies, because an
  // observer may extend the declaration.
  fiber.registry.emit_event(fiber, Mounted)
  // `fiber.ts:314-319`: a parent that is already unloading makes the child's
  // teardown responsible for draining, so the load is skipped.
  if fiber.uid.val is Some(_) && parent.state() != Unloading {
    for name in plugin.inject.names() {
      fiber.check_impl(name)
    }
    fiber.refresh()
  }
  fiber
}

///|
/// The fiber's id, `None` once it is disposed.
/// Source: `fiber.ts:186` `uid` — `0` for the root fiber, `null` once disposed.
/// The root context owns no fiber here, so a mounted fiber's uid is its owner
/// id and never `0`.
pub fn[V] Fiber::uid(self : Fiber[V]) -> Int? {
  self.uid.val
}

///|
/// The owner id this fiber is registered under.
fn[V] Fiber::owner_id(self : Fiber[V]) -> Int {
  self.owner.id
}

///|
/// The context the plugin callback runs in.
/// Source: `fiber.ts:188` `ctx` — the parent context extended with this fiber.
pub fn[V] Fiber::ctx(self : Fiber[V]) -> Context[V] {
  self.ctx
}

///|
/// The current lifecycle state.
/// Source: `fiber.ts:574-579` `_getState` — a disposed uid wins, then a recorded
/// error, then the epoch: a fiber whose dependencies are all satisfied is
/// `ACTIVE`, one still waiting is `PENDING`. `LOADING` and `UNLOADING` are
/// transient and are only observed by an observer during a transition.
pub fn[V] Fiber::state(self : Fiber[V]) -> FiberState {
  self.state.val
}

///|
/// The validated plugin config — the port's `effectiveConfig` (`fiber.ts:655-657`),
/// since a private field already needs an accessor.
/// Source: `fiber.ts:190` `config`.
pub fn[V] Fiber::config(self : Fiber[V]) -> Config {
  self.config.val
}

///|
/// The raw config retained for the next activation, without evaluating or
/// validating it.
/// Source: `fiber.ts:642-644` `get rawConfig()` (`e199aa1bc7`).
pub fn[V] Fiber::raw_config(self : Fiber[V]) -> Config {
  self.raw_config.val
}

///|
/// Retain raw input for the next activation without publishing it or
/// triggering an update.
/// Source: `fiber.ts:648-651` `set rawConfig(config)`.
pub fn[V] Fiber::set_raw_config(self : Fiber[V], config : Config) -> Unit {
  self.raw_config.val = config
}

///|
/// The services this fiber requires, in declaration order.
/// Source: `fiber.ts:225` `inject`.
pub fn[V] Fiber::inject(self : Fiber[V]) -> Inject {
  self.plugin.inject
}

///|
/// Whether this fiber requires `name`.
fn[V] Fiber::injects(self : Fiber[V], name : String) -> Bool {
  self.plugin.inject.names().contains(name)
}

///|
/// The failure that stopped this fiber, if any.
/// Source: `fiber.ts:708` — `await()` rethrows the recorded reason.
pub fn[V] Fiber::error(self : Fiber[V]) -> FiberError? {
  self.error.val
}

///|
/// The plugin's display name, inherited from the nearest named ancestor, else
/// `"root"`.
/// Source: `fiber.ts:336-343` — TS walks `fiber.parent.fiber` until it reaches
/// the root; the owner name carried by each context on the parent chain is the
/// same walk, since a fiber's own context is the one holding its name.
pub fn[V] Fiber::name(self : Fiber[V]) -> String {
  let mut current : Context[V]? = Some(self.ctx)
  while current is Some(ctx) {
    if ctx.owner_name() != "" {
      return ctx.owner_name()
    }
    current = ctx.parent()
  }
  "root"
}

///|
/// Throw if the fiber has already been disposed.
/// Source: `fiber.ts:351-354` `assertActive` — the uid is cleared before
/// unloading starts, so an effect cannot be created against a dying fiber.
pub fn[V] Fiber::assert_active(self : Fiber[V]) -> Result[Unit, FiberError] {
  match self.uid.val {
    Some(_) => Ok(())
    None => Err(InactiveEffect)
  }
}

///|
/// Register a cleanup-aware effect on this fiber.
/// Source: `fiber.ts:415-561` `effect` — `body` runs immediately and the
/// disposers it registers with the scope run in reverse order either when the
/// returned disposer is called or when the fiber unloads, whichever comes
/// first. Calling the disposer twice is a no-op. A disposed fiber, or one that
/// is already `UNLOADING`, refuses the registration.
///
/// The returned disposer is the one `Context::effect` already builds; this
/// method adds the fiber-level admission checks.
pub fn[V] Fiber::effect(
  self : Fiber[V],
  body : (EffectScope) -> Unit,
) -> Result[Disposable, FiberError] {
  match self.assert_active() {
    Err(error) => return Err(error)
    Ok(_) => ()
  }
  if self.state.val == Unloading {
    return Err(InactiveEffect)
  }
  Ok(self.ctx.effect(body))
}

///|
/// Dispose and immediately reload this plugin with its current config.
/// Source: `fiber.ts:718-723` `restart` — unloading first guarantees the reload
/// re-runs the callback from a clean stack.
pub fn[V] Fiber::restart(self : Fiber[V]) -> Result[Unit, FiberError] {
  match self.assert_active() {
    Err(error) => return Err(error)
    Ok(_) => ()
  }
  let _ = self.set_epoch(inactive_epoch)
  self.refresh()
  self.await_result()
}

///|
/// Validate and apply a new config, then restart the plugin.
/// Source: `fiber.ts:801-840` `update`.
///
/// An `ACTIVE` fiber resolves the candidate *before* anything is replaced, so a
/// rejected config leaves both the raw input and the running config untouched.
/// A fiber that is not `ACTIVE` stores the raw config and re-resolves
/// dependencies instead of restarting, because config resolution may read
/// injected services that are not there yet. Either path clears the recorded
/// failure: `update` is the only way a failed fiber recovers
/// (`fiber.ts:655-656`).
pub fn[V] Fiber::update(
  self : Fiber[V],
  config : Config,
) -> Result[Unit, FiberError] {
  match self.assert_active() {
    Err(error) => return Err(error)
    Ok(_) => ()
  }
  if self.state.val != Active {
    self.raw_config.val = config
    self.error.val = None
    let _ = self.set_epoch(inactive_epoch)
    self.refresh()
    return Ok(())
  }
  match self.resolve_config(config) {
    Err(error) => return Err(error)
    Ok(_) => ()
  }
  self.raw_config.val = config
  self.error.val = None
  self.restart()
}

///|
/// Wait for the current lifecycle work and report the startup error.
/// Source: `fiber.ts:698-710` `await`, renamed because `await` is a reserved
/// word in MoonBit — TS awaits the in-flight transition and rethrows `_error`.
/// Sync-first leaves nothing to wait for, so this reports the recorded failure;
/// a fiber that is `PENDING` because a service is missing is *not* a failure and
/// reports `Ok`.
pub fn[V] Fiber::await_result(self : Fiber[V]) -> Result[Unit, FiberError] {
  match self.error.val {
    Some(error) => Err(error)
    None => Ok(())
  }
}

///|
/// Dispose this fiber: unload the plugin, then detach it from its runtime.
/// Source: `fiber.ts:265-297` — the disposer TS registers on the parent, run
/// either by an explicit `fiber.dispose()` or by the parent unloading.
///
/// The uid is cleared first, so a reentrant call from inside a disposer is a
/// no-op and a new effect is refused while the teardown runs.
pub fn[V] Fiber::dispose(self : Fiber[V]) -> Unit {
  self.teardown()
}

///|
/// The teardown body, shared by `dispose` and by the parent's disposal stack.
/// Source: `fiber.ts:267-296`.
fn[V] Fiber::teardown(self : Fiber[V]) -> Unit {
  match self.uid.val {
    None => return
    Some(uid) => {
      self.uid.val = None
      self.registry.emit_event(self, Disposed)
      // `fiber.ts:270-275`: the fiber leaves its runtime, and the runtime goes
      // with the last fiber.
      self.registry.detach(self.plugin, uid)
      // `fiber.ts:276-286`: drop to the inactive epoch, which unloads, and
      // handle the fiber that was already inactive — a `PENDING` fiber can still
      // own effects registered by an observer.
      let transitioned = self.set_epoch(inactive_epoch)
      if !transitioned {
        self.state.val = Unloading
        self.unload()
      }
    }
  }
}

///|
/// Recompute the dependency epoch and drive the transition it implies.
/// Source: `fiber.ts:611-623` `_refresh` — the epoch is the empty string with
/// one `:<uid>` suffix per satisfied dependency, or `inactive_epoch` as soon as
/// one is missing. Two fibers that depend on the same provider therefore share
/// an epoch, and a provider that is replaced changes it.
fn[V] Fiber::refresh(self : Fiber[V]) -> Unit {
  let mut epoch = ""
  for name in self.plugin.inject.names() {
    match self.checked.get(name) {
      None => {
        epoch = inactive_epoch
        break
      }
      Some(held) => epoch = epoch + ":" + held.owner.to_string()
    }
  }
  let _ = self.set_epoch(epoch)
}

///|
/// Apply a new epoch and run the load or unload it implies.
/// Source: `fiber.ts:625-639` `_setEpoch` — an unchanged epoch is a no-op; a
/// move out of `inactive_epoch` loads, anything else unloads.
///
/// Returns whether a transition ran, which is how `teardown` tells a fiber that
/// unloaded through the epoch change from one it still has to unload itself. An
/// epoch written while a transition is already running returns `false` for the
/// same reason TS returns early on `inertia`: the running transition owns the
/// decision.
fn[V] Fiber::set_epoch(self : Fiber[V], epoch : String) -> Bool {
  let old = self.epoch.val
  if epoch == old {
    return false
  }
  // Source: `fiber.ts:655-656` — a failed fiber only recovers through
  // `update()`, which clears the error; a dependency change neither retries the
  // callback nor leaves the `FAILED` state.
  if self.error.val is Some(_) {
    return false
  }
  self.epoch.val = epoch
  // The epoch is recorded before this check, exactly as in TS: a transition
  // already running re-reads it when it finishes, so a service that reappears
  // mid-unload still reloads the fiber.
  if self.busy.val {
    return false
  }
  self.busy.val = true
  let was_active = self.state.val == Active
  if epoch != inactive_epoch && old == inactive_epoch {
    self.state.val = Loading
    self.registry.emit_event(self, StatusChanged(Loading))
    self.reload()
  } else {
    self.state.val = Unloading
    self.registry.emit_event(self, StatusChanged(Unloading))
    // Source: `fiber.ts:609-623` + `:734-739` — leaving `ACTIVE` notifies the
    // dependents *before* this fiber's own effects run, so a dependent may still
    // reach the service while it tears down. TS then waits for the dependents;
    // the sync port has already run them to completion here. This replaces the
    // notification the provision disposer used to make after the effects had
    // been drained.
    if was_active {
      self.notify_provisions()
    }
    self.unload()
  }
  self.busy.val = false
  true
}

///|
/// Wake the fibers that require a service this fiber provides.
/// Source: `fiber.ts:617-622` — the scan of the reflect store for the
/// implementations one fiber owns.
fn[V] Fiber::notify_provisions(self : Fiber[V]) -> Unit {
  for name in self.ctx.provided_names(self.owner.id) {
    self.registry.notify([name], self.ctx)
  }
}

///|
/// Record which implementation satisfies `name`, if any.
/// Source: `fiber.ts:597-609` `_checkImpl` — a name that is not registered, or
/// whose service is not available to this fiber, drops out of the satisfied set.
fn[V] Fiber::check_impl(self : Fiber[V], name : String) -> Unit {
  match self.ctx.live_impl(name) {
    None => self.checked.remove(name)
    Some(held) =>
      if held.available() {
        self.checked[name] = held
      } else {
        self.checked.remove(name)
      }
  }
}

///|
/// Evaluate and validate a candidate config without publishing it.
/// Source: `fiber.ts:653-668` `resolveConfig` (`e199aa1bc7`) — TS first runs
/// the `internal/config` waterfall, which the port does not have, then applies
/// the runtime's schema. Nothing is published, the raw input is not replaced
/// and the running config is untouched; a rejected candidate reports
/// `ConfigIssues`.
pub fn[V] Fiber::resolve_config(
  self : Fiber[V],
  config : Config,
) -> Result[Config, FiberError] {
  match (self.plugin.validate)(config) {
    Ok(resolved) => Ok(resolved)
    Err(issues) => Err(ConfigIssues(issues))
  }
}

///|
/// Run the plugin callback for this activation.
/// Source: `fiber.ts:247-263` `EffectRunner.execute` — TS also handles a class
/// plugin and its init hooks, and collects whatever the body returns; here the
/// callback is the only shape and registers its own teardown.
fn[V] Fiber::execute(self : Fiber[V]) -> Result[Unit, FiberError] {
  try {
    (self.plugin.callback)(self.ctx, self.config.val)
    Ok(())
  } catch {
    error => Err(Startup(error.to_string()))
  }
}

///|
/// Load the plugin: resolve its config, run the callback, and settle the state.
/// Source: `fiber.ts:646-673` `_reload`.
///
/// The satisfied-dependency snapshot is taken before the callback runs, so a
/// service the plugin itself provides is not visible through `store`. A failure
/// anywhere in the load is recorded and returns the fiber to the inactive epoch,
/// which unloads whatever the partial load registered.
fn[V] Fiber::reload(self : Fiber[V]) -> Unit {
  self.store.val = Some(Map(self.checked.to_array()))
  let old_epoch = self.epoch.val
  match self.resolve_config(self.raw_config.val) {
    Err(error) => {
      self.error.val = Some(error)
      self.epoch.val = inactive_epoch
    }
    Ok(config) => {
      self.config.val = config
      match self.execute() {
        Ok(_) => self.error.val = None
        Err(error) => {
          self.error.val = Some(error)
          self.epoch.val = inactive_epoch
        }
      }
    }
  }
  // `fiber.ts:665-672`: the epoch may have moved under us — a disposer that ran
  // during the load, or a failed load — in which case this activation is stale
  // and the fiber unloads instead of settling.
  if self.epoch.val == old_epoch {
    self.settle()
  } else {
    self.state.val = Unloading
    self.registry.emit_event(self, StatusChanged(Unloading))
    self.unload()
  }
}

///|
/// Unload the plugin: drain the disposal stack, drop the dependency snapshot,
/// and settle.
/// Source: `fiber.ts:675-696` `_unload` — TS runs the reversed snapshot
/// concurrently and logs each failure; the port runs them in reverse order and
/// lets a raising disposer reach the caller.
fn[V] Fiber::unload(self : Fiber[V]) -> Unit {
  let disposers = self.owner.disposers
  let pending : Array[Disposable] = []
  let mut index = disposers.length() - 1
  while index >= 0 {
    pending.push(disposers[index])
    index = index - 1
  }
  disposers.clear()
  for dispose in pending {
    dispose()
  }
  self.store.val = None
  if self.epoch.val == inactive_epoch {
    self.settle()
  } else {
    // The epoch moved back to active while unloading, so reload.
    self.state.val = Loading
    self.registry.emit_event(self, StatusChanged(Loading))
    self.reload()
  }
}

///|
/// Settle into the state the fiber's uid, error and epoch imply, and notify the
/// dependents of everything this fiber provides.
/// Source: `fiber.ts:609-623` `_updateState` — a state change emits
/// `internal/status`, and a crossing of `ACTIVE` wakes the fibers that require
/// a service this one provides, because a service is only visible while its
/// provider is active.
fn[V] Fiber::settle(self : Fiber[V]) -> Unit {
  let old = self.state.val
  let next = self.derived_state()
  self.state.val = next
  // No "unchanged state" guard: `settle` is only reached from the end of a load
  // or an unload, where the state is the transient `LOADING` or `UNLOADING`, and
  // `derived_state` never returns a transient one. TS needs the guard because
  // two concurrent transitions can both land here.
  self.registry.emit_event(self, StatusChanged(next))
  // Leaving `ACTIVE` is notified from `set_epoch`, before the effects drain;
  // only entering it is left to the settled state.
  if next == Active && old != Active {
    self.notify_provisions()
  }
}

///|
/// The state the fiber's uid, error and epoch imply.
/// Source: `fiber.ts:574-579` `_getState`.
fn[V] Fiber::derived_state(self : Fiber[V]) -> FiberState {
  match self.uid.val {
    None => Disposed
    Some(_) =>
      match self.error.val {
        Some(_) => Failed
        None => if self.epoch.val != inactive_epoch { Active } else { Pending }
      }
  }
}
