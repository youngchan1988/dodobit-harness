// Cordis context: the service container plugins read services from, plus the
// scoped children (`extend` / `isolate` / `intercept`) that decide which entry
// a service name resolves to.
//
// Ported from deepseek-harness `vendor/cordis/src/context.ts` (the `Context`
// class, lines 42-146) and the service-resolution half of
// `vendor/cordis/src/reflect.ts` (lines 208-305): `get` / `set` / `provide`
// replace the proxy traps, so every read and write is an explicit call.
//
// Deviations from the TS source:
// - No proxy. TS reads `ctx.tools` through `ReflectService.handler`, which also
//   routes through `internal/get` and `internal/set` waterfall events; here the
//   caller writes `ctx.get("tools")`, and the typed accessors the plan calls for
//   are the host's own wrappers over that call. The waterfall interception of
//   service reads therefore has no stage-2 counterpart.
// - Service values are the module type parameter `V` (see `registry.mbt`), so a
//   context is typed by the host's service value type.
// - `ctx.root` is not a stored field and not public API here: the root is found
//   by walking parents, which is the lookup the prototype chain performed, and
//   only `label_for` needs it. A MoonBit context has no identity to test a
//   returned root against, so exposing it would add an untestable accessor.
// - The `symbols.isolate` / `symbols.intercept` maps become `Scope` chains of
//   string keys. `extend` / `isolate` / `intercept` only ever add a link, so a
//   lookup walks the same parent links TS walked with `Object.create`.
// - rc.12's inject metadata is a map on the fiber's context (`inject` below)
//   instead of a link on the intercept chain: a plugin's object-form `inject`
//   config resolves at the *lowest* precedence, so an ancestor `intercept`
//   overrides it (`service.ts:99-112`). `isolate(name)` drops the entry for
//   `name`, which is rc.12's "an isolated context never falls back to the
//   enclosing plugin's injected metadata" rule.
// - `Context.root` becoming `ctx[symbols.root]` has no public counterpart: the
//   port already keeps the root lookup private (`Context::root`), so there is
//   no public `ctx.root` to remove. The `Service.config`/`resolveConfig` rename
//   to `metadata`/`resolveIntercept` is likewise not mirrored: the port has no
//   typed intercept-metadata layer, only the flat `Config` map.
// - `accessor` / `mixin` (`reflect.ts:345-390`) are proxy machinery — they
//   project a service onto `ctx.<key>` — and are replaced by explicit calls.
//   `events` / `logger` as context services are not installed here: stage 1's
//   buses are per-domain records. `registry` is installed in stage 3 as the
//   `PluginRegistry` field below, because it constructs fibers.
// - `fiber.effect` (`fiber.ts:427-460`) becomes `Context::effect` plus an
//   owner-scoped disposal stack. The owner is shared by `extend`ed children,
//   exactly as the prototype chain shares the parent's `fiber`
//   (`context.ts:101`), and `Context::dispose` is the context-level stand-in
//   for `fiber.dispose()`.
// - Stage 3 gives the owner the two things a fiber needs from its context: the
//   lifecycle `state` that gates `get` / `available` (`reflect.ts:241`,
//   `fiber.ts:597-609`) and the display `name` that `fiber.name` walks
//   (`fiber.ts:336-343`). A fiber's own context is a child that carries a fresh
//   owner, so the disposal stack and the state are exactly that fiber's.
// - `provide` also records the property in `reflect.props` and rejects a name
//   already declared as an accessor (`reflect.ts:279-284`); with no accessors
//   there is nothing to collide with.
// - 4.0.5's `index.ts` re-exports the `Volatile` / `VolatileSnapshot` types
//   from `@deepseek-ai/cosmokit` (readonly references a volatile config schema
//   returns, read through `.get()`). The port has no cosmokit or config-schema
//   layer, no port file reads a volatile schema, and the loader that commits
//   volatile-only changes (`loader/volatile-update`) is unported with the
//   plugin-loader, so the two type re-exports have no consumer here and are
//   not ported.

///|
/// A disposer: the teardown callback a registration hands back.
/// Source: `utils.ts:69` `Disposable` — the function TS stores in
/// `DisposableList` and runs on unload.
pub type Disposable = () -> Unit

///|
/// One link in an `Object.create`-style scope chain.
/// Source: `context.ts:122-124` (`isolate`) and `context.ts:142-144`
/// (`intercept`) — each link owns one map and inherits from its parent, so the
/// chain shape only ever grows at the leaf while a lookup still sees a write
/// made to an ancestor afterwards.
priv struct Scope[T] {
  parent : Scope[T]?
  own : Map[String, T]
}

///|
/// An empty root link.
fn[T] Scope::root() -> Scope[T] {
  { parent: None, own: Map([]), }
}

///|
/// A child link holding one own entry.
fn[T] Scope::child(parent : Scope[T], key : String, value : T) -> Scope[T] {
  { parent: Some(parent), own: Map([(key, value)]), }
}

///|
/// Resolve `key` in this link or the nearest ancestor that owns it.
/// Source: the prototype lookup TS gets from `Object.create` — an own entry of
/// a nearer link shadows the same key further up.
fn[T] Scope::lookup(self : Scope[T], key : String) -> T? {
  let mut current : Scope[T]? = Some(self)
  while current is Some(link) {
    match link.own.get(key) {
      Some(value) => return Some(value)
      None => current = link.parent
    }
  }
  None
}

///|
/// Every own value stored for `key`, ancestor first.
/// Source: `service.ts:87-94` — the `while (this.name in intercept)` walk with
/// `configs.unshift(...)` collects ancestors before descendants, so the nearer
/// entry applies later.
fn[T] Scope::values(self : Scope[T], key : String) -> Array[T] {
  let links : Array[Scope[T]] = []
  let mut current : Scope[T]? = Some(self)
  while current is Some(link) {
    links.push(link)
    current = link.parent
  }
  let values : Array[T] = []
  for index = links.length() - 1; index >= 0; index = index - 1 {
    match links[index].own.get(key) {
      Some(value) => values.push(value)
      None => ()
    }
  }
  values
}

///|
/// Write one own entry into this link.
/// Source: `reflect.ts:286` — `ctx.root[isolate][name] ??= Symbol(name)`: the
/// default label is allocated on the *root* scope (`label_for` resolves the
/// root first), which is why a later write is still visible to every descendant
/// link created before it.
fn[T] Scope::insert(self : Scope[T], key : String, value : T) -> Unit {
  self.own[key] = value
}

///|
/// Allocate the next owner id.
/// Source: `registry.ts:206-208` `RegistryService.counter` — TS mints fiber
/// uids from the registry; with no fiber yet, owners are numbered from the same
/// kind of module-local source.
let owner_counter : Ref[Int] = { val: 0, }

///|
fn next_owner_id() -> Int {
  owner_counter.val = owner_counter.val + 1
  owner_counter.val
}

///|
/// Allocate a fresh isolation label.
/// Source: `reflect.ts:286` — `Symbol(name)`; a string stands in for the symbol
/// per the port's key convention.
let label_counter : Ref[Int] = { val: 0, }

///|
fn fresh_label(name : String) -> String {
  label_counter.val = label_counter.val + 1
  "cordis.isolate." + name + "#" + label_counter.val.to_string()
}

///|
/// Identity, lifecycle state and disposal stack of the unit that owns
/// registrations.
/// TS hangs all three on `Fiber`; the root context creates one and every
/// `extend`ed child shares it, mirroring the prototype chain through which a
/// child reads its parent's `fiber` (`context.ts:101`). A plugin fiber hands its
/// own context a *fresh* owner (`fiber.ts:236` `parent.extend({ fiber: this })`),
/// which is what makes the disposal stack and the state that fiber's.
///
/// The two `Ref` fields are the fiber's shared identity: a fiber holds the same
/// `Owner` value as its context, so writing the state through either handle is
/// visible to both.
priv struct Owner {
  id : Int
  /// `FiberState` — `Active` for a context that owns no fiber (the root), the
  /// fiber's state otherwise. Source: `fiber.ts:194` `state`.
  state : Ref[FiberState]
  /// Display name of the fiber mounted on this owner, `""` when none.
  /// Source: `fiber.ts:339` `fiber.runtime?.name`, read by `fiber.name`.
  name : Ref[String]
  disposers : Array[Disposable]
}

///|
/// The owner of a context that mounts no fiber: the root.
/// Source: `fiber.ts:320-332` — the root fiber is `ACTIVE` from the start, so a
/// root context's services and effects are live immediately.
fn Owner::root() -> Owner {
  {
    id: next_owner_id(),
    state: { val: Active, },
    name: { val: "", },
    disposers: [],
  }
}

///|
/// The owner of one plugin fiber, starting `PENDING` like the fiber itself.
/// Source: `fiber.ts:194` — `public state = FiberState.PENDING`.
fn Owner::plugin(name : String) -> Owner {
  {
    id: next_owner_id(),
    state: { val: Pending, },
    name: { val: name, },
    disposers: [],
  }
}

///|
/// Register a disposer to run when the owner unloads.
fn Owner::push(self : Owner, dispose : Disposable) -> Unit {
  self.disposers.push(dispose)
}

///|
/// Unwind every registration, newest first.
/// Source: `fiber.ts` `dispose()` draining `DisposableList.clear()`
/// (`utils.ts:27-31`), which reverses the snapshot it took.
fn Owner::dispose(self : Owner) -> Unit {
  dispose_all(self.disposers)
}

///|
/// Run disposers in reverse registration order.
/// Source: `fiber.ts:444-446` — `disposables.splice(0).reverse()`: the list is
/// emptied first, so a disposer that registers more work does not extend the
/// unwind that is already running.
fn dispose_all(disposers : Array[Disposable]) -> Unit {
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
}

///|
/// Collects the disposers an effect body registers.
/// Source: `fiber.ts:69-93` — a TS effect body returns one disposer or is a
/// generator yielding several; MoonBit has no generators, so the body pushes
/// each disposer into the scope as it registers it.
pub struct EffectScope {
  priv disposers : Array[Disposable]
}

///|
/// Register a disposer with this effect.
pub fn EffectScope::push(self : EffectScope, dispose : Disposable) -> Unit {
  self.disposers.push(dispose)
}

///|
/// How many disposers this effect has collected.
pub fn EffectScope::size(self : EffectScope) -> Int {
  self.disposers.length()
}

///|
/// A context: a repository of services plus the scoping metadata that decides
/// which entry a service name resolves to.
/// Source: `context.ts:42-146` — TS resolves reads through a proxy over a
/// prototype chain; here `get` / `set` / `provide` are explicit calls and the
/// chain is the `Scope` links below.
pub struct Context[V] {
  priv parent : Context[V]?
  priv owner : Owner
  priv isolate : Scope[String]
  priv intercept : Scope[Config]
  /// The object-form `inject` metadata of the fiber mounted on this context.
  /// Source: `service.ts:99-112` — `resolveIntercept` prepends the admitting
  /// fiber's injected value, so it is the lowest-precedence entry. Held here
  /// rather than on the intercept chain because `isolate(name)` has to discard
  /// it without affecting any other name.
  priv inject : Map[String, Config]
  priv store : ServiceStore[V]
  priv registry : PluginRegistry[V]
}

///|
/// Create the root context, its service store and its plugin registry.
/// Source: `context.ts:71-84` — TS also installs `fiber`, `reflect`, `events`
/// and `logger` here; the store replaces `reflect`, and the registry is shared
/// by every context descending from this one, as `ctx.registry` is.
pub fn[V] Context::new() -> Context[V] {
  {
    parent: None,
    owner: Owner::root(),
    isolate: Scope::root(),
    intercept: Scope::root(),
    inject: Map([]),
    store: ServiceStore::new(),
    registry: PluginRegistry::new(),
  }
}

///|
/// The root context this one descends from.
/// Source: `context.ts:22` `root` — computed by walking parents, which is the
/// lookup the prototype chain performed. TS exposes `ctx.root` as public API;
/// here it is the internal step `label_for` needs, because a MoonBit context
/// has no identity to test a returned root against.
fn[V] Context::root(self : Context[V]) -> Context[V] {
  match self.parent {
    Some(parent) => parent.root()
    None => self
  }
}

///|
/// Create a child context that inherits every scope of this one, without
/// mutating the parent.
/// Source: `context.ts:99-107` `extend`, renamed because `extend` is a reserved
/// word in MoonBit. The `meta` argument of the TS version carries the shadow /
/// isolate / intercept bookkeeping of the proxy; the explicit scopes below
/// replace it, so this takes no argument.
pub fn[V] Context::extend_scope(self : Context[V]) -> Context[V] {
  {
    parent: Some(self),
    owner: self.owner,
    isolate: self.isolate,
    intercept: self.intercept,
    inject: self.inject,
    store: self.store,
    registry: self.registry,
  }
}

///|
/// Create a child context owned by `owner` instead of inheriting this one's.
/// Source: `fiber.ts:236` — `parent.extend({ fiber: this })`: TS shadows the
/// inherited `fiber` property with the child fiber, so the child's `effect` and
/// `provide` register against the child fiber's disposal stack. Passing a fresh
/// `Owner` here is that shadowing; every other scope is inherited unchanged.
fn[V] Context::extend_owned(
  self : Context[V],
  owner : Owner,
  inject : Map[String, Config],
) -> Context[V] {
  {
    parent: Some(self),
    owner,
    isolate: self.isolate,
    intercept: self.intercept,
    inject,
    store: self.store,
    registry: self.registry,
  }
}

///|
/// This context's parent, or `None` for the root.
/// Source: `context.ts:101` — the prototype link `fiber.name` walks.
fn[V] Context::parent(self : Context[V]) -> Context[V]? {
  self.parent
}

///|
/// The display name of the fiber that owns this context, `""` when none.
fn[V] Context::owner_name(self : Context[V]) -> String {
  self.owner.name.val
}

///|
/// The plugin registry every context of this application shares.
/// Source: `context.ts:32` — `ctx.registry`, mixed onto every context by
/// `reflect.ts:221`.
pub fn[V] Context::registry(self : Context[V]) -> PluginRegistry[V] {
  self.registry
}

///|
/// The lifecycle state of the fiber that owns this context.
/// Source: `fiber.ts:194` — `ctx.fiber.state`; the root context reports
/// `ACTIVE` because it owns no fiber and never unloads.
pub fn[V] Context::state(self : Context[V]) -> FiberState {
  self.owner.state.val
}

///|
/// Whether the unit owning this context is still live.
/// Source: `fiber.ts:351-354` `assertActive` — a disposed fiber has no uid.
fn[V] Context::owner_live(self : Context[V]) -> Bool {
  self.owner.state.val != Disposed
}

///|
/// Register a disposer on this context's owner without wrapping it in an
/// effect. Used by `Fiber` to mount a child plugin's teardown.
/// Source: `fiber.ts:265-297` — `parent.fiber.effect(() => { ... return dispose })`.
fn[V] Context::push_disposer(self : Context[V], dispose : Disposable) -> Unit {
  self.owner.push(dispose)
}

///|
/// Create a child context with an independent service scope for `name`.
/// Source: `context.ts:121-125` `isolate` — reads and writes of `name` below
/// the returned context resolve against `label` instead of the parent's, and
/// two contexts that pass the same `label` join scopes. The default label is a
/// fresh one, TS's `Symbol(name)`.
pub fn[V] Context::isolate(
  self : Context[V],
  name : String,
  label? : String,
) -> Context[V] {
  let label = match label {
    Some(label) => label
    None => fresh_label(name)
  }
  {
    parent: Some(self),
    owner: self.owner,
    isolate: Scope::child(self.isolate, name, label),
    intercept: self.intercept,
    // rc.12: an isolated context never falls back to the enclosing plugin's
    // injected metadata for the isolated name, so its entry is dropped. The
    // other names keep the enclosing plugin's declarations.
    inject: {
      let kept : Map[String, Config] = Map([])
      for key, config in self.inject {
        if key != name {
          kept[key] = config
        }
      }
      kept
    },
    store: self.store,
    registry: self.registry,
  }
}

///|
/// Create a child context carrying extra intercept config for `name`.
/// Source: `context.ts:141-145` `intercept` — plugins loaded below the returned
/// context see the entry merged into that service's resolved config, ancestors
/// applying first (`Context::resolve_config`). The parent is not affected.
pub fn[V] Context::intercept(
  self : Context[V],
  name : String,
  config : Config,
) -> Context[V] {
  {
    parent: Some(self),
    owner: self.owner,
    isolate: self.isolate,
    intercept: Scope::child(self.intercept, name, config),
    inject: self.inject,
    store: self.store,
    registry: self.registry,
  }
}

///|
/// Resolve the isolation label `name` reads and writes under, allocating the
/// default label on the root scope when no link declares one.
/// Source: `reflect.ts:286-287` — `ctx.root[isolate][name] ??= Symbol(name)`
/// followed by `key = ctx[isolate][name]`. The allocation lands on the root
/// link, so descendants created before it still see it.
fn[V] Context::label_for(self : Context[V], name : String) -> String {
  match self.isolate.lookup(name) {
    Some(label) => label
    None => {
      let label = fresh_label(name)
      self.root().isolate.insert(name, label)
      label
    }
  }
}

///|
/// The isolation label `name` currently resolves to on this context's chain, or
/// `None` when no ancestor declared one.
/// Source: `reflect.ts:286-287` — the read half of `label_for`, exposed because
/// a caller that wants to *observe* a scope rather than join one must not
/// allocate the default label on the root. `Context::get` reads the same link
/// for a service; this reads it for a name that carries no entry, which is how
/// a tag living in the isolation chain is looked up.
pub fn[V] Context::label(self : Context[V], name : String) -> String? {
  self.isolate.lookup(name)
}

///|
/// Read a service without the `inject` requirement.
/// Source: `reflect.ts:233-243` — the entry is looked up by the label `name`
/// resolves to, and an unprovided name reads as `None` rather than allocating a
/// label. `strict` (TS's default) hides implementations whose providing fiber is
/// not `ACTIVE`, which is how a service stays invisible while its provider is
/// still loading or already unloading (`reflect.ts:241`).
pub fn[V] Context::get(
  self : Context[V],
  name : String,
  strict? : Bool = true,
) -> V? {
  match self.isolate.lookup(name) {
    Some(label) => self.store.get(label, strict~)
    None => None
  }
}

///|
/// The service names this context's owner has registered.
/// Source: `fiber.ts:590-594` — `_updateState` scans the reflect store for the
/// implementations one fiber owns, so it can wake their dependents when the
/// fiber enters or leaves `ACTIVE`.
fn[V] Context::provided_names(self : Context[V], owner : Int) -> Array[String] {
  self.store.names_of(owner)
}

///|
/// The live implementation registered for `name`, or `None`.
/// Source: `reflect.ts:237-243` `_getImpl` — the record itself, not just its
/// value, because the fiber needs the providing owner's id for its dependency
/// epoch (`fiber.ts:614-622`).
fn[V] Context::live_impl(self : Context[V], name : String) -> Impl[V]? {
  match self.isolate.lookup(name) {
    Some(label) => self.store.live_impl(label)
    None => None
  }
}

///|
/// Whether `name` is provided in this context's scope.
/// Source: `reflect.ts:199-205` — the proxy's `has` trap answers for declared
/// services, regardless of whether the service's availability predicate passes;
/// dependency declarations ask `missing` instead.
pub fn[V] Context::has(self : Context[V], name : String) -> Bool {
  self.get(name) is Some(_)
}

///|
/// Overwrite the value of a service this context's owner provided.
/// Source: `reflect.ts:254-265` `set` — `NotProvided` when nothing is
/// registered for the name's label, `NotOwner` when another owner registered it.
pub fn[V] Context::set(
  self : Context[V],
  name : String,
  value : V,
) -> Result[Unit, RegistryError] {
  match self.isolate.lookup(name) {
    None => Err(NotProvided(name))
    Some(label) => self.store.set(label, name, value, self.owner.id)
  }
}

///|
/// Register `value` as the service `name`, owned by this context's owner, and
/// return the disposer that unregisters it.
/// Source: `reflect.ts:277-305` `provide` — TS wraps the registration in
/// `ctx.fiber.effect(...)`, so the service is unregistered when the returned
/// disposer runs or the owning fiber unloads, whichever comes first; the same
/// disposer is pushed onto the owner here.
///
/// The registration records the owner's lifecycle state, so `get` / `available`
/// hide it until the providing fiber is `ACTIVE` (`reflect.ts:241`), and
/// unregistering it notifies the dependents waiting on it
/// (`reflect.ts:299-300`).
pub fn[V] Context::provide(
  self : Context[V],
  name : String,
  value : V,
  check? : () -> Bool,
) -> Result[Disposable, RegistryError] {
  let label = self.label_for(name)
  let state = self.owner.state
  let read_state = fn() { state.val }
  let registered = match check {
    Some(check) =>
      self.store.provide(
        label,
        name,
        value,
        self.owner.id,
        state=read_state,
        check~,
      )
    None =>
      self.store.provide(label, name, value, self.owner.id, state=read_state)
  }
  match registered {
    Err(error) => Err(error)
    Ok(_) => {
      // `reflect.ts:294-296`: a registration made by a context that is already
      // active wakes its dependents immediately; one made mid-load does not,
      // because the fiber's crossing into `ACTIVE` notifies for it.
      if self.owner.state.val == Active {
        self.registry.notify([name], self)
      }
      let mut live = true
      let dispose = fn() {
        if live {
          live = false
          self.store.remove(label)
          // Waking the dependents of a withdrawn service is what turns a
          // running plugin back into PENDING (`reflect.ts:299-300`).
          self.registry.notify([name], self)
        }
      }
      self.owner.push(dispose)
      Ok(dispose)
    }
  }
}

///|
/// Whether `other` resolves `name` to the same isolation scope as this context.
/// Source: `service.ts:61-63` `Service[filter]` — the identity test that keeps
/// a service's listeners from firing across isolation boundaries. Two contexts
/// that never declared a scope for `name` both read the unallocated scope, and
/// so agree.
pub fn[V] Context::same_scope(
  self : Context[V],
  other : Context[V],
  name : String,
) -> Bool {
  match (self.isolate.lookup(name), other.isolate.lookup(name)) {
    (Some(left), Some(right)) => left == right
    (None, None) => true
    _ => false
  }
}

///|
/// Merge the config recorded for `name` on this context's chain.
/// Source: `service.ts:99-112` `[symbols.resolveIntercept]` — the admitting
/// fiber's injected metadata applies first (rc.12: lowest precedence), then
/// the intercept entries from the root down, `base` is prepended and `head`
/// appended, and the fallback merge is a shallow `Object.assign`.
pub fn[V] Context::resolve_config(
  self : Context[V],
  name : String,
  base? : Config = Config::empty(),
  head? : Config = Config::empty(),
) -> Config {
  let mut merged = base
  match self.inject.get(name) {
    Some(config) => merged = merged.merge(config)
    None => ()
  }
  for config in self.intercept.values(name) {
    merged = merged.merge(config)
  }
  merged.merge(head)
}

///|
/// Whether `name` resolves to a service whose providing fiber is `ACTIVE` and
/// whose `check` predicate passes.
/// Source: `fiber.ts:597-609` `_checkImpl` — a dependency is satisfied only
/// when the implementation exists, its fiber is active, and its availability
/// predicate passes.
fn[V] Context::available(self : Context[V], name : String) -> Bool {
  match self.isolate.lookup(name) {
    Some(label) => self.store.available(label)
    None => false
  }
}

///|
/// The required services this context does not satisfy, in declaration order.
/// Source: `primer:11` — a plugin that names required services only loads while
/// those services exist; `fiber.ts:597-609` adds the providing fiber's state and
/// the availability predicate to "exists".
pub fn[V] Context::missing(self : Context[V], inject : Inject) -> Array[String] {
  inject.names().filter(fn(name) { !self.available(name) })
}

///|
/// Report the first unsatisfied dependency of a declaration.
/// Source: `primer:11` with `reflect.ts:159-161` — a fiber waits for the
/// service and reports `cannot get required service "x"` when one is read while
/// inactive. `Context::require` keeps the stage-2 static verdict for callers
/// that want a yes/no answer; `Fiber` is the thing that actually waits, by
/// staying `PENDING` until the dependency appears.
pub fn[V] Context::require(
  self : Context[V],
  inject : Inject,
) -> Result[Unit, RegistryError] {
  let missing = self.missing(inject)
  if missing.length() == 0 {
    Ok(())
  } else {
    Err(MissingDependency(missing[0]))
  }
}

///|
/// Register a reversible effect on this context.
/// Source: `fiber.ts:427-460` `effect` — the body runs immediately, the
/// disposers it registers run in reverse order when the returned disposer is
/// called or the owner unloads, whichever comes first, and calling the returned
/// disposer twice is a no-op.
pub fn[V] Context::effect(
  self : Context[V],
  body : (EffectScope) -> Unit,
) -> Disposable {
  let scope : EffectScope = { disposers: [], }
  body(scope)
  let mut live = true
  let dispose = fn() {
    if live {
      live = false
      dispose_all(scope.disposers)
    }
  }
  self.owner.push(dispose)
  dispose
}

///|
/// Unwind every registration owned by this context's owner, newest first.
/// Source: `fiber.ts:675-696` `_unload` draining the disposal stack.
///
/// This is the context-level drain, kept for contexts that own no fiber (the
/// root, and any context a host builds with `Context::new`). A plugin's context
/// is owned by a `Fiber`; use `Fiber::dispose` there, which drains the same
/// stack and additionally runs the fiber's state transition and detaches it from
/// its plugin runtime.
pub fn[V] Context::dispose(self : Context[V]) -> Unit {
  self.owner.dispose()
}
