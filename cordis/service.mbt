// Cordis services: the named API a plugin exposes on a context.
//
// Ported from deepseek-harness `vendor/cordis/src/service.ts` (lines 11-102).
//
// Deviations from the TS source:
// - TS `Service` is an abstract class whose constructor registers the instance
//   through `ctx.reflect.provide(name, this, this[Service.check])` and, for a
//   service with an `[Service.invoke]` body, wraps it in a callable proxy
//   (`createCallable`, `utils.ts:226`). MoonBit has no inheritance and no proxy,
//   so `Service` is a record of the `(ctx, name)` pair, `register` performs the
//   explicit `ctx.provide` call, and a service implementation is the host's own
//   value type (`V`) rather than a subclass of this record.
// - `Service[extend]` (`service.ts:65-73`) derives an extended instance by
//   object surgery; derivation is left to the host.
// - `Config.merge` (`service.ts:97-99`, schemastery) is not ported, so
//   `resolve_config` always takes the shallow-merge path.
// - `Service[Symbol.hasInstance]` (`service.ts:104-114`) is a cross-realm
//   `instanceof` shim with no MoonBit analogue.

///|
/// A service that exposes a named API on the context it was created with.
/// Source: `service.ts:11-59` — the TS constructor stores `ctx` and `name` on
/// the instance and registers it; here the pair is its own record and
/// registration is the separate `register` call.
pub struct Service[V] {
  priv ctx : Context[V]
  priv name : String
}

///|
/// Bind a service name to the context it is provided in.
pub fn[V] Service::new(ctx : Context[V], name : String) -> Service[V] {
  { ctx, name, }
}

///|
/// The service name this instance is registered under.
pub fn[V] Service::name(self : Service[V]) -> String {
  self.name
}

///|
/// The context this service was created with.
pub fn[V] Service::ctx(self : Service[V]) -> Context[V] {
  self.ctx
}

///|
/// Whether `other` resolves this service to the same isolation scope.
/// Source: `service.ts:61-63` `[symbols.filter]` — the predicate a dispatch
/// consults to decide whether a listener owned by `other` may observe this
/// service's events.
pub fn[V] Service::filter(self : Service[V], other : Context[V]) -> Bool {
  self.ctx.same_scope(other, self.name)
}

///|
/// Register `value` as this service in the context it was created with.
/// Source: `service.ts:57` — `self.ctx.reflect.provide(name, self, check)`; the
/// returned disposer unregisters the service.
pub fn[V] Service::register(
  self : Service[V],
  value : V,
  check? : () -> Bool,
) -> Result[Disposable, RegistryError] {
  match check {
    Some(check) => self.ctx.provide(self.name, value, check~)
    None => self.ctx.provide(self.name, value)
  }
}

///|
/// Merge the config recorded for this service on the context's chain.
/// Source: `service.ts:99-112` `[symbols.resolveIntercept]` — the admitting
/// fiber's injected metadata applies first (lowest precedence), then the
/// intercept entries from the root down.
///
/// rc.12 renamed `resolveConfig` to `resolveIntercept` and dropped `base` /
/// `head`; the port keeps the two parameters (existing callers use them) and the
/// flat `Config` merge instead of the overridable `mergeIntercept` hook, which
/// needs per-service metadata types the port does not have.
pub fn[V] Service::resolve_config(
  self : Service[V],
  base? : Config = Config::empty(),
  head? : Config = Config::empty(),
) -> Config {
  self.ctx.resolve_config(self.name, base~, head~)
}
