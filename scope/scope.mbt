// Scoped-context primitive: mint a Cordis context that tags registrations with
// an opaque identity and build routing-only event carriers for that identity.
//
// Ported from deepseek-harness `packages/core/scope/src/index.ts` (204 lines).
//
// Deviations from the TS source:
// - `ScopeKey` is `object` compared by identity in TS. A MoonBit value has no
//   identity to compare, so a key wraps a minted id and `Eq` compares that id;
//   a host mints one key per registration world, which is also what the two
//   maps below are keyed by. TS keys them weakly, which the port cannot do, and
//   the confirmed plan already accepts a self-implemented list for that reason.
// - The `Symbol('dsh.scope')` context tag becomes a link in the existing
//   isolation chain: `Context::isolate` already gives a per-context value the
//   nearest-wins lookup a tag needs, and `Context::label` reads it back without
//   allocating. Nothing resolves a service named `dsh.scope`, so the tag stays
//   invisible to service resolution.
// - `scopeTarget(base, key)` reads the base's `[Context.filter]`; here the base
//   filter is a closure argument, because a MoonBit value carries no filter
//   symbol. "Preserves the receiver" becomes "calls the base filter", and the
//   carrier is its own type, so `isScopeCarrier` is answered by the type checker
//   instead of a lookup.
// - `throw new Error(...)` becomes `Err(ScopeError)`, per the plan's
//   `extends Error` -> enum + `Result` mapping; the backing fiber's own failure
//   travels as the ported `FiberError`.
// - `quiesceFiber`, and the `disposing` promise that shares its completion
//   between racing callers, collapse into the fiber's own teardown: the port is
//   synchronous, so a fiber has settled by the time `dispose` returns and
//   calling teardown again is already a no-op.
// - `ctx.plugin(scope)` mints one runtime per scope here, where TS reuses the
//   single module-level `scope` function. The fibers a caller can enumerate are
//   the same either way; only `PluginRegistry::size`, which counts runtimes,
//   reports one per scope instead of one for all of them.

///|
/// An opaque, identity-compared scope key.
/// Source: `index.ts:15` `type ScopeKey = object` — TS compares the object
/// itself, so the minted id below is the MoonBit identity.
pub struct ScopeKey {
  priv id : Int
} derive(Eq, Hash, Debug)

///|
/// The next scope-key identity.
let scope_key_counter : Ref[Int] = { val: 0, }

///|
/// Mint a fresh scope key.
pub fn ScopeKey::new() -> ScopeKey {
  scope_key_counter.val = scope_key_counter.val + 1
  { id: scope_key_counter.val, }
}

///|
/// Errors this primitive reports.
/// Source: `index.ts:56` and `index.ts:74` for the two parent-chain rejections,
/// and `index.ts:139` `ctx.plugin(scope)` for the mount, whose failure the port
/// carries as the fiber's own error rather than a thrown `CordisError`.
pub(all) enum ScopeError {
  /// The link would close a cycle — `index.ts:56`. Every chain consumer walks
  /// parents to the root, so a cycle must be rejected at the write.
  Cycle
  /// The key already has a parent: there is no open re-link path, so only the
  /// binding returned by the original bind may move it — `index.ts:74`.
  AlreadyBound
  /// The scope's backing fiber could not be mounted.
  Mount(@cordis.FiberError)
} derive(Eq, Debug)

///|
/// The enclosing scope of each key. One relation powers both directions of
/// scope nesting: registration views inherit DOWN the chain (a child scope sees
/// its ancestors' layers), and event admission extends UP it (a listener tagged
/// with an ancestor receives events dispatched to a descendant key).
/// Source: `index.ts:32-39` `scopeParents`.
let scope_parents : Map[ScopeKey, ScopeKey] = Map([])

///|
/// Cycle-checked write shared by the bind and every rebind.
/// Source: `index.ts:53-59` `linkScopeParent`.
fn link_scope_parent(
  key : ScopeKey,
  parent : ScopeKey,
) -> Result[Unit, ScopeError] {
  let mut cursor : ScopeKey? = Some(parent)
  while cursor is Some(current) {
    if current == key {
      return Err(Cycle)
    }
    cursor = scope_parents.get(current)
  }
  scope_parents[key] = parent
  Ok(())
}

///|
/// The privileged handle to move one scope key's parent link.
/// Source: `index.ts:41-51` `ScopeParentBinding` — holding the value is the
/// authorization, because the bind hands it only to the original binder.
pub struct ScopeParentBinding {
  priv key : ScopeKey
}

///|
/// Bind `parent` as `key`'s enclosing scope, once.
/// Source: `index.ts:61-82` `bindScopeParent` — a key that already has a parent
/// throws, so a scope's ancestry cannot be moved by anyone but the original
/// binder, who alone receives the binding.
pub fn bind_scope_parent(
  key : ScopeKey,
  parent : ScopeKey,
) -> Result[ScopeParentBinding, ScopeError] {
  if scope_parents.contains(key) {
    return Err(AlreadyBound)
  }
  match link_scope_parent(key, parent) {
    Err(error) => Err(error)
    Ok(_) => Ok({ key, })
  }
}

///|
/// Re-link the bound key to a different parent, with the same cycle check as the
/// bind.
/// Source: `index.ts:78-80`. Valid only while nothing produced under the old
/// parent is retained — the blank-session recompose contract, which the holder
/// upholds because this relation cannot see what a session logged.
pub fn ScopeParentBinding::rebind(
  self : ScopeParentBinding,
  parent : ScopeKey,
) -> Result[Unit, ScopeError] {
  link_scope_parent(self.key, parent)
}

///|
/// Read one key's enclosing scope.
/// Source: `index.ts:84-91` `scopeParentOf` — `None` for a root scope.
pub fn scope_parent_of(key : ScopeKey) -> ScopeKey? {
  scope_parents.get(key)
}

///|
/// The chain from a key to its root ancestor.
/// Source: `index.ts:93-102` `scopeChainOf` — keys nearest-first:
/// `[key, parent, grandparent, …]`, and the empty chain for `None`
/// (`index.ts:100` walks nothing).
pub fn scope_chain_of(key : ScopeKey?) -> Array[ScopeKey] {
  let chain : Array[ScopeKey] = []
  let mut cursor = key
  while cursor is Some(current) {
    chain.push(current)
    cursor = scope_parents.get(current)
  }
  chain
}

///|
/// A minted registration scope and its quiescent disposal boundaries.
/// Source: `index.ts:104-112` `Scope`.
pub struct Scope[V] {
  priv ctx : @cordis.Context[V]
  priv raw_disposer : @cordis.Disposable
}

///|
/// Context through which scope-owned registrations are made.
/// Source: `index.ts:106` `ctx` — the minting fiber's context carries the tag,
/// so a registration made through it is both scope-visible and scope-lifetime.
pub fn[V] Scope::ctx(self : Scope[V]) -> @cordis.Context[V] {
  self.ctx
}

///|
/// Exact Cordis disposer, for nesting this scope in an ordered composite effect.
/// Source: `index.ts:108` `rawDispose` — handed out as the fiber's own disposer
/// so a caller composing teardown order can place it exactly.
pub fn[V] Scope::raw_disposer(self : Scope[V]) -> @cordis.Disposable {
  self.raw_disposer
}

///|
/// Dispose every scope-owned registration.
/// Source: `index.ts:110-111` — racing calls share one completion. TS caches a
/// `disposing` promise to make that literal; with no asynchronous teardown left
/// to await, the shared completion is the fiber teardown's own single-shot
/// guard (`fiber.ts:265-297`), so a repeat call and a call after a raw disposal
/// are no-ops rather than a second unwind.
pub fn[V] Scope::dispose(self : Scope[V]) -> Unit {
  (self.raw_disposer)()
}

///|
/// The isolation label carrying one scope key's context tag.
/// Source: `index.ts:18` — the tag is one symbol per key, so its label is its
/// own name rather than the per-name default `label_for` allocates.
fn scope_tag(key : ScopeKey) -> String {
  "dsh.scope#" + key.id.to_string()
}

///|
/// The key each minted tag names.
/// Source: `index.ts:154-156` `scopeOf` — TS reads the tag straight off the
/// context; the label string is the tag here, so this resolves it back.
let scope_tags : Map[String, ScopeKey] = Map([])

///|
/// The no-op plugin that backs one scope, mounted so the scope owns a fiber.
/// Source: `index.ts:121` `function scope(): void {}`.
fn[V] scope_plugin() -> @cordis.Plugin[V] {
  let apply : (@cordis.Context[V], @cordis.Config) -> Unit raise = fn(
    _ctx,
    _config,
  ) {

  }
  @cordis.Plugin::new("scope", apply)
}

///|
/// Mint a scope under `ctx`.
/// Source: `index.ts:129-147` `createScope`. The scoped context inherits the
/// minting plugin's dependency API — it is the mounted fiber's own context,
/// tagged — and owns every registration made through it.
pub fn[V] create_scope(
  ctx : @cordis.Context[V],
  key : ScopeKey,
  parent? : ScopeKey,
) -> Result[Scope[V], ScopeError] {
  match parent {
    Some(parent) =>
      match bind_scope_parent(key, parent) {
        Err(error) => return Err(error)
        Ok(_) => ()
      }
    None => ()
  }
  // `index.ts:121` — the no-op backing plugin. Mounting it is what gives the
  // scope a fiber, and therefore a disposal stack of its own.
  let fiber = match ctx.registry().plugin(ctx, scope_plugin()) {
    Err(error) => return Err(Mount(error))
    Ok(fiber) => fiber
  }
  let tag = scope_tag(key)
  scope_tags[tag] = key
  // `index.ts:140` `fiber.ctx.extend({ [kScope]: key })`: the tag is a link on
  // the fiber's own chain, so every context derived from it still reports it.
  let scoped = fiber.ctx().isolate("dsh.scope", label=tag)
  let raw_disposer = fn() { fiber.dispose() }
  Ok({ ctx: scoped, raw_disposer, })
}

///|
/// Read the nearest scope tag inherited by a context.
/// Source: `index.ts:149-156` `scopeOf` — `None` for an unscoped context, and
/// for a context whose chain tags a name this primitive did not mint.
pub fn[V] scope_of(ctx : @cordis.Context[V]) -> ScopeKey? {
  match ctx.label("dsh.scope") {
    Some(tag) => scope_tags.get(tag)
    None => None
  }
}

///|
/// A routing-only event receiver built by `scope_target`. The subject stays
/// available only through the event arguments, and the carrier carries routing
/// state only.
/// Source: `index.ts:22-27` `Scoped<T>` together with the `[Context.filter]`
/// method `scopeTarget` installs (`index.ts:170-185`). TS brands a plain object
/// with the subject type for dispatch checking; here the carrier is its own
/// type, which is that brand.
pub struct ScopeCarrier[V] {
  priv key : ScopeKey?
  priv base : ((@cordis.Context[V]) -> Bool)?
}

///|
/// Build an opaque receiver that preserves the base filter, admits untagged
/// listeners globally, and admits tagged listeners for a matching key or any of
/// its ancestors.
/// Source: `index.ts:158-185` `scopeTarget` — a listener owned by an enclosing
/// scope receives every descendant scope's events, which is what lets one
/// standing composition observe each of the agents composed under it. A tag
/// BELOW the dispatch key stays excluded: events flow up the chain, never down.
pub fn[V] scope_target(
  base_filter : ((@cordis.Context[V]) -> Bool)?,
  key : ScopeKey?,
) -> ScopeCarrier[V] {
  { key, base: base_filter, }
}

///|
/// The routing key this carrier was built for.
/// Source: `index.ts:196-204` `carrierKeyOf` — `None` for an unkeyed carrier,
/// which is distinct from a non-carrier: the caller knows which it holds.
pub fn[V] ScopeCarrier::key(self : ScopeCarrier[V]) -> ScopeKey? {
  self.key
}

///|
/// Whether a listener owned by `ctx` may observe an event dispatched with this
/// carrier.
/// Source: `index.ts:172-182` — the filter `scopeTarget` installs. The base
/// filter is consulted first, as TS calls `baseFilter.call(base, ctx)`, and an
/// untagged listener is admitted for any dispatch key.
pub fn[V] ScopeCarrier::admits(
  self : ScopeCarrier[V],
  ctx : @cordis.Context[V],
) -> Bool {
  match self.base {
    Some(base) => if !base(ctx) { return false }
    None => ()
  }
  match scope_of(ctx) {
    None => true
    Some(tag) => {
      let mut cursor = self.key
      while cursor is Some(current) {
        if current == tag {
          return true
        }
        cursor = scope_parents.get(current)
      }
      false
    }
  }
}

///|
/// The carrier as the predicate an event dispatch takes.
/// Source: `index.ts:171` — `ctx.emit(receiver, …)` reads the receiver's
/// `[Context.filter]`; `EventBus::emit` takes that predicate as an argument.
pub fn[V] ScopeCarrier::filter(
  self : ScopeCarrier[V],
) -> (@cordis.Context[V]) -> Bool {
  fn(ctx) { self.admits(ctx) }
}
