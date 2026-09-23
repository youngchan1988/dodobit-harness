// Cordis service registry: the name-keyed service store, the dependency
// declarations plugins use to require services, and the errors registration
// reports.
//
// Ported from deepseek-harness `vendor/cordis/src/registry.ts` (the `Inject`
// declaration contract, lines 12-89) and `vendor/cordis/src/reflect.ts` (the
// store behind `ctx.get` / `ctx.set` / `ctx.provide`, lines 208-305).
// `registry.ts`'s plugin half — `RegistryService.plugin` / `inject`, plugin
// runtimes and `DisposableList<Fiber>` — constructs fibers, so it lands in
// stage 3, in `fiber.mbt` alongside `Fiber`.
//
// Deviations from the TS source:
// - Service values are the module type parameter `V` instead of `any`: a
//   MoonBit map is homogeneous and trait objects cannot be downcast, so the
//   host names its service value type once (a service enum) and the whole
//   context is typed by it.
// - `symbol` keys become strings (the port's collision-avoidance convention).
//   The isolation label TS allocates with `Symbol(name)` (`reflect.ts:286`) is
//   a fresh string; it only has to be unique, because two contexts join a scope
//   by sharing the same label value.
// - Intercept configs are `Config` records instead of arbitrary objects. The
//   merge TS falls back to is a shallow `Object.assign` (`service.ts:100`),
//   which is exactly a key-wise overwrite; the schemastery `Config.merge` that
//   could merge deeply is not ported.
// - `Inject.resolve`'s class-inheritance branch (`registry.ts:77-81`, keyed by
//   `symbols.checkProto`) has no MoonBit analogue: decorators and class
//   inheritance are not ported, so a declaration is either the array form or
//   the object form.
// - Errors are `RegistryError` values in `Result` rather than thrown `Error`s.

///|
/// A service's intercept config: a flat string-keyed record.
/// Source: `service.ts:86-102` — TS carries the service's config type `T` and
/// merges it with a shallow `Object.assign` unless the service declares a
/// `Config.merge`; the port keeps the fallback, whose contract is "later keys
/// win".
pub(all) struct Config {
  priv fields : Map[String, String]
} derive(Eq, Debug)

///|
/// The empty config — the result of merging nothing.
pub fn Config::empty() -> Config {
  { fields: Map([]), }
}

///|
/// Build a config from `key → value` pairs; a repeated key keeps its last
/// value, as `Object.assign` does.
pub fn Config::of(fields : Array[(String, String)]) -> Config {
  let map : Map[String, String] = Map([])
  for entry in fields {
    map[entry.0] = entry.1
  }
  { fields: map, }
}

///|
/// Read one entry, or `None` when the key is absent.
pub fn Config::get(self : Config, key : String) -> String? {
  self.fields.get(key)
}

///|
/// Number of entries.
pub fn Config::size(self : Config) -> Int {
  self.fields.length()
}

///|
/// Every entry as `key → value` pairs.
pub fn Config::entries(self : Config) -> Array[(String, String)] {
  self.fields.to_array()
}

///|
/// Shallow merge: `other`'s entries overwrite this config's.
/// Source: `service.ts:100` — `Object.assign({}, ...configs)` copies own
/// enumerable keys left to right, so the last writer of a key wins.
pub fn Config::merge(self : Config, other : Config) -> Config {
  let merged = Map(self.fields.to_array())
  for key, value in other.fields {
    merged[key] = value
  }
  { fields: merged, }
}

///|
/// A service dependency declaration: the services a plugin requires before it
/// may load. Source: `registry.ts:19` —
/// `(keyof M)[] | { [K in keyof M]?: M[K] }`.
pub(all) enum Inject {
  /// Array form, `inject: ['tools', 'llm']` — names only.
  Names(Array[String])
  /// Object form, `inject: { tools: null, llm: cfg }` — names with the
  /// intercept config the plugin context resolves that service under.
  Configs(Array[(String, Config?)])
}

///|
/// Normalize a declaration to `name → optional intercept config`, keeping
/// declaration order. Source: `registry.ts:71-88` `Inject.resolve` — the array
/// form records a `null` config per name, the object form keeps its own
/// (`inject[name] ?? null`).
///
/// TS returns a `Dict`; an ordered array is used here so a caller can report
/// dependencies in the order they were declared.
pub fn Inject::resolve(self : Inject) -> Array[(String, Config?)] {
  match self {
    Names(names) => names.map(fn(name) { (name, (None : Config?)) })
    Configs(entries) => entries
  }
}

///|
/// The required service names, in declaration order.
pub fn Inject::names(self : Inject) -> Array[String] {
  self.resolve().map(fn(entry) { entry.0 })
}

///|
/// Errors the registry reports. TS throws an `Error` with each of these
/// messages; the port returns them in `Result`, per the plan's
/// `extends Error` → `enum` + `Result` mapping.
pub(all) enum RegistryError {
  /// `cannot set property "x" without provide` — `reflect.ts:257-259`.
  NotProvided(String)
  /// `cannot set property "x" in multiple fibers` — `reflect.ts:260-262`: only
  /// the owner that provided a service may overwrite it.
  NotOwner(String)
  /// `service "x" has been registered at <...>` — `reflect.ts:289-291`. The
  /// second field identifies the holding owner; TS names the holding fiber,
  /// which stage 2 represents by its owner id.
  AlreadyProvided(String, Int)
  /// `cannot get required service "x"` — `reflect.ts:159-161`, reported by
  /// `Context::require` for a declaration that is not satisfied right now. A
  /// `Fiber` does not report this: it stays `PENDING` until the service
  /// appears, which is the wait `require` stands in for.
  MissingDependency(String)
} derive(Eq, Debug)

///|
/// A registered service implementation.
/// Source: `reflect.ts:116-125` `Impl` — `owner` is the owning context's owner
/// id, standing in for TS's `fiber` reference (a MoonBit context has no identity
/// to compare), and `check` is the optional availability predicate a service may
/// declare (`service.ts:14-15`).
///
/// `name` is the registered service name, needed by `names_of` so a fiber can
/// report which services it provides (`fiber.ts:590-594`); `state` reads the
/// providing fiber's lifecycle state, which is what `strict` filtering
/// consults (`reflect.ts:241`). A registration made by a context that owns no
/// fiber passes no `state` and is therefore always visible.
///
/// `state` is a read-back predicate rather than the state itself, because the
/// provider's fiber keeps running after the registration: the store must see
/// the state as it is at read time, not as it was at registration time.
priv struct Impl[V] {
  name : String
  value : V
  owner : Int
  state : (() -> FiberState)?
  check : (() -> Bool)?
}

///|
/// Whether a dependent may see this implementation.
/// Source: `reflect.ts:237-243` `_getImpl` — an implementation whose fiber is
/// not `ACTIVE` is invisible, so a service stays hidden while its provider is
/// loading or unloading.
fn[V] Impl::live(self : Impl[V]) -> Bool {
  match self.state {
    Some(state) => state() == Active
    None => true
  }
}

///|
/// Whether a dependent may load against this implementation.
/// Source: `fiber.ts:597-609` `_checkImpl` — live, and its `check` predicate
/// passes. TS also treats a predicate that throws as unavailable; there is no
/// exception to catch here, so a predicate that aborts propagates instead.
fn[V] Impl::available(self : Impl[V]) -> Bool {
  if !self.live() {
    return false
  }
  match self.check {
    Some(check) => check()
    None => true
  }
}

///|
/// Service implementations keyed by isolation label.
/// Source: `reflect.ts:209` `ReflectService.store` — TS keys entries by the
/// scope `symbol` it resolves a name to; labels are strings here.
///
/// The label is the caller's scope key: two contexts share a service exactly
/// when they resolve the name to the same label.
pub struct ServiceStore[V] {
  priv impls : Map[String, Impl[V]]
}

///|
/// Create an empty store.
pub fn[V] ServiceStore::new() -> ServiceStore[V] {
  { impls: Map([]), }
}

///|
/// Read the service registered under `label`.
/// Source: `reflect.ts:237-243` `_getImpl` — an unregistered label reads as
/// `None`. `strict` (TS's default) additionally hides an implementation whose
/// providing fiber is not `ACTIVE`.
pub fn[V] ServiceStore::get(
  self : ServiceStore[V],
  label : String,
  strict? : Bool = true,
) -> V? {
  match self.impls.get(label) {
    Some(held) => if !strict || held.live() { Some(held.value) } else { None }
    None => None
  }
}

///|
/// The live implementation registered under `label`, or `None`.
/// Source: `reflect.ts:237-243` `_getImpl` with `strict` on — the record itself
/// rather than its value, because the fiber that reads it needs the providing
/// owner's id to build its dependency epoch (`fiber.ts:614-622`).
fn[V] ServiceStore::live_impl(
  self : ServiceStore[V],
  label : String,
) -> Impl[V]? {
  match self.impls.get(label) {
    Some(held) => if held.live() { Some(held) } else { None }
    None => None
  }
}

///|
/// The names registered by `owner`, in registration order.
/// Source: `fiber.ts:590-594` — `_updateState` scans the reflect store for the
/// implementations this fiber owns so it can notify their dependents when the
/// fiber enters or leaves `ACTIVE`.
fn[V] ServiceStore::names_of(
  self : ServiceStore[V],
  owner : Int,
) -> Array[String] {
  let names : Array[String] = []
  for _, held in self.impls {
    if held.owner == owner {
      names.push(held.name)
    }
  }
  names
}

///|
/// Whether a service is registered under `label`.
pub fn[V] ServiceStore::contains(
  self : ServiceStore[V],
  label : String,
) -> Bool {
  self.impls.contains(label)
}

///|
/// Number of registered services.
pub fn[V] ServiceStore::size(self : ServiceStore[V]) -> Int {
  self.impls.length()
}

///|
/// Whether the service registered under `label` is one a dependent may load
/// against.
/// Source: `fiber.ts:597-609` `_checkImpl` — the providing fiber must be
/// `ACTIVE` and the service's `check` predicate, when it declares one, must
/// pass.
pub fn[V] ServiceStore::available(
  self : ServiceStore[V],
  label : String,
) -> Bool {
  match self.impls.get(label) {
    Some(held) => held.available()
    None => false
  }
}

///|
/// Register `value` as the service `name` under `label`, owned by `owner`.
/// Source: `reflect.ts:288-292` — the duplicate check is against the label's
/// current occupant, and the error reports that occupant. `state` is the
/// providing fiber's lifecycle state, read back by `strict` filtering.
pub fn[V] ServiceStore::provide(
  self : ServiceStore[V],
  label : String,
  name : String,
  value : V,
  owner : Int,
  state? : () -> FiberState,
  check? : () -> Bool,
) -> Result[Unit, RegistryError] {
  match self.impls.get(label) {
    Some(existing) => Err(AlreadyProvided(name, existing.owner))
    None => {
      self.impls[label] = { name, value, owner, state, check, }
      Ok(())
    }
  }
}

///|
/// Overwrite the value registered under `label`.
/// Source: `reflect.ts:254-265` `set` — `NotProvided` when the label holds
/// nothing, `NotOwner` when a different owner registered it.
pub fn[V] ServiceStore::set(
  self : ServiceStore[V],
  label : String,
  name : String,
  value : V,
  owner : Int,
) -> Result[Unit, RegistryError] {
  match self.impls.get(label) {
    None => Err(NotProvided(name))
    Some(held) =>
      if held.owner == owner {
        self.impls[label] = {
          name: held.name,
          value,
          owner,
          state: held.state,
          check: held.check,
        }
        Ok(())
      } else {
        Err(NotOwner(name))
      }
  }
}

///|
/// Unregister the service held under `label`.
/// Source: `reflect.ts:297-303` — the effect disposer deletes the store entry.
pub fn[V] ServiceStore::remove(self : ServiceStore[V], label : String) -> Unit {
  self.impls.remove(label)
}
