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
// - `accessor` / `mixin` (`reflect.ts:345-390`) are proxy machinery — they
//   project a service onto `ctx.<key>` — and are replaced by explicit calls.
//   `events` / `logger` / `registry` as context services are not installed
//   here: stage 1's buses are per-domain records, and the plugin registry needs
//   `Fiber`.
// - `fiber.effect` (`fiber.ts:427-460`) becomes `Context::effect` plus an
//   owner-scoped disposal stack. The owner is shared by `extend`ed children,
//   exactly as the prototype chain shares the parent's `fiber`
//   (`context.ts:101`), and `Context::dispose` is the stage-2 stand-in for
//   `fiber.dispose()`.
// - `provide` also records the property in `reflect.props` and rejects a name
//   already declared as an accessor (`reflect.ts:279-284`); with no accessors
//   there is nothing to collide with.
// - `get`'s `strict` flag has no stage-2 analogue: it gates on
//   `impl.fiber.state !== ACTIVE` (`reflect.ts:241`), and there is no fiber
//   state to consult before stage 3.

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
/// Identity and disposal stack of the unit that owns registrations.
/// TS hangs both on `Fiber`; until `Fiber` is ported the root context creates
/// one and every `extend`ed child shares it, mirroring the prototype chain
/// through which a child reads its parent's `fiber` (`context.ts:101`).
priv struct Owner {
  id : Int
  disposers : Array[Disposable]
}

///|
fn Owner::new() -> Owner {
  { id: next_owner_id(), disposers: [], }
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
  priv store : ServiceStore[V]
}

///|
/// Create the root context and its service store.
/// Source: `context.ts:71-84` — TS also installs `fiber`, `reflect`, `registry`,
/// `events` and `logger` here; the store replaces `reflect`, and the remaining
/// services arrive in later stages.
pub fn[V] Context::new() -> Context[V] {
  {
    parent: None,
    owner: Owner::new(),
    isolate: Scope::root(),
    intercept: Scope::root(),
    store: ServiceStore::new(),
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
    store: self.store,
  }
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
    store: self.store,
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
    store: self.store,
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
/// Read a service without the `inject` requirement.
/// Source: `reflect.ts:233-243` — the entry is looked up by the label `name`
/// resolves to, and an unprovided name reads as `None` rather than allocating a
/// label.
pub fn[V] Context::get(self : Context[V], name : String) -> V? {
  match self.isolate.lookup(name) {
    Some(label) => self.store.get(label)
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
pub fn[V] Context::provide(
  self : Context[V],
  name : String,
  value : V,
  check? : () -> Bool,
) -> Result[Disposable, RegistryError] {
  let label = self.label_for(name)
  let registered = match check {
    Some(check) => self.store.provide(label, name, value, self.owner.id, check~)
    None => self.store.provide(label, name, value, self.owner.id)
  }
  match registered {
    Err(error) => Err(error)
    Ok(_) => {
      let mut live = true
      let dispose = fn() {
        if live {
          live = false
          self.store.remove(label)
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
/// Merge the intercept config recorded for `name` on this context's ancestors.
/// Source: `service.ts:86-102` `[symbols.resolveConfig]` — entries closer to
/// the root apply first, `base` is prepended and `head` appended, and the
/// fallback merge is a shallow `Object.assign`.
pub fn[V] Context::resolve_config(
  self : Context[V],
  name : String,
  base? : Config = Config::empty(),
  head? : Config = Config::empty(),
) -> Config {
  let mut merged = base
  for config in self.intercept.values(name) {
    merged = merged.merge(config)
  }
  merged.merge(head)
}

///|
/// Whether `name` resolves to a service that is registered and reports itself
/// available. Source: `fiber.ts:597-609` `_checkImpl` — a dependency is
/// satisfied only when the implementation exists and its `check` predicate
/// passes.
fn[V] Context::available(self : Context[V], name : String) -> Bool {
  match self.isolate.lookup(name) {
    Some(label) => self.store.available(label)
    None => false
  }
}

///|
/// The required services this context does not satisfy, in declaration order.
/// Source: `primer:11` — a plugin that names required services only loads while
/// those services exist; `fiber.ts:597-609` adds the availability predicate to
/// "exists".
pub fn[V] Context::missing(self : Context[V], inject : Inject) -> Array[String] {
  inject.names().filter(fn(name) { !self.available(name) })
}

///|
/// Report the first unsatisfied dependency of a declaration.
/// Source: `primer:11` with `reflect.ts:159-161` — a fiber waits for the
/// service and reports `cannot get required service "x"` when one is read while
/// inactive. With no fiber to suspend (stage 3), the wait degrades to this
/// static verdict, which the delivery notes record as the stage-2 deviation.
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
/// Source: `fiber.ts` `dispose()` — the stage-2 stand-in for `fiber.dispose()`;
/// `extend`ed children share the owner, as they share the parent's fiber.
pub fn[V] Context::dispose(self : Context[V]) -> Unit {
  self.owner.dispose()
}
