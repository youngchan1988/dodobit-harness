// Shared insertion-ordered storage and effect ownership for scope-aware
// registries.
//
// Ported from deepseek-harness `packages/core/scope/src/store.ts` (267 lines).
//
// Deviations from the TS source:
// - `Map` plus its native live iterator becomes the private `Table`. MoonBit's
//   `Map` is insertion-ordered and upserts in place, so the storage half is the
//   same, but its iterator stops at the length it started with, which cannot
//   express "live within one nonempty table generation". The explicit order
//   array is what a cursor walks; draining still swaps in a fresh table
//   (`store.ts:52`), which is what detaches an existing cursor from later
//   insertions.
// - A cursor is a value exposing `next` / `to_array` rather than a JS iterator,
//   so `[...values]` reads as `values.to_array()`.
// - `throw this.duplicateError(name)` and a throwing `action` / `onChange`
//   become `Err(String)`: those diagnostics are the caller's in TS, so the port
//   keeps the message instead of an `Error` value.
// - `options.label` is not ported, because effect labels are not (stage 3);
//   `notify` survives as a keyword argument.
// - `Context::effect` runs its body immediately and always registers its
//   disposer, so a registration that fails leaves one no-op disposer on the
//   owner's stack where TS's failed effect registers nothing. The rollback the
//   spec asserts is otherwise exact: the failed registration still reclaims the
//   layer it did not finish creating, and still reports the change.

///|
/// One table generation: the insertion order of its keys plus their values.
/// Source: `store.ts:31` (`private data = new Map()`) and `store.ts:52`
/// (`this.data = new Map()`), which the port splits into the order array and the
/// lookup map it already needs.
priv struct Table[K, V] {
  /// Identity of this generation, so an undo can tell whether the table it
  /// captured is still the one in use — `store.ts:52`'s `this.data === data`.
  id : Int
  order : Array[K]
  data : Map[K, V]
}

///|
/// The next table identity.
let table_counter : Ref[Int] = { val: 0, }

///|
/// An empty table generation.
fn[K : Eq + Hash, V] Table::new() -> Table[K, V] {
  table_counter.val = table_counter.val + 1
  { id: table_counter.val, order: [], data: Map([]), }
}

///|
/// Insert one entry, keeping a key's original position when it is overwritten.
fn[K : Eq + Hash, V] Table::insert(
  self : Table[K, V],
  key : K,
  value : V,
) -> Unit {
  if !self.data.contains(key) {
    self.order.push(key)
  }
  self.data[key] = value
}

///|
/// Remove one key and report whether it was there.
fn[K : Eq + Hash, V] Table::remove(self : Table[K, V], key : K) -> Bool {
  // The order array is the source of truth for membership, because
  // `Map::remove` reports nothing and the two halves are written together.
  match index_of(self.order, key) {
    None => false
    Some(index) => {
      self.data.remove(key)
      let _ = self.order.remove(index)
      true
    }
  }
}

///|
/// Read one value.
fn[K : Eq + Hash, V] Table::get(self : Table[K, V], key : K) -> V? {
  self.data.get(key)
}

///|
/// Test one key for membership.
fn[K : Eq + Hash, V] Table::contains(self : Table[K, V], key : K) -> Bool {
  self.data.contains(key)
}

///|
/// Test whether this table has no entries.
fn[K, V] Table::is_empty(self : Table[K, V]) -> Bool {
  self.order.length() == 0
}

///|
/// Where `key` sits in `array`, or `None` when it is absent.
/// The `Array::remove` of a table relies on this: removing an out-of-range
/// index aborts, so the index is resolved first.
fn[K : Eq] index_of(array : Array[K], key : K) -> Int? {
  for index, item in array {
    if item == key {
      return Some(index)
    }
  }
  None
}

///|
/// A live cursor over one named table generation, yielding `(name, value)`.
/// Source: `store.ts:86-88` `entries` — TS returns the map's native iterator,
/// which stays live inside one table generation and is detached by a drain.
pub struct EntryCursor[V] {
  priv table : Table[String, V]
  priv mut index : Int
}

///|
/// Advance the cursor, or report the generation's end.
pub fn[V] EntryCursor::next(self : EntryCursor[V]) -> (String, V)? {
  match self.table.order.get(self.index) {
    None => None
    Some(name) => {
      self.index = self.index + 1
      // The order array and the value map are written together, so a name the
      // order holds always has a value to pair with it.
      self.table.get(name).map(fn(value) { (name, value) })
    }
  }
}

///|
/// Collect the rest of this cursor's entries.
pub fn[V] EntryCursor::to_array(self : EntryCursor[V]) -> Array[(String, V)] {
  let entries : Array[(String, V)] = []
  while self.next() is Some(entry) {
    entries.push(entry)
  }
  entries
}

///|
/// A live cursor over one named table generation, yielding names.
/// Source: `store.ts:74-80` `keys`.
pub struct NameCursor[V] {
  priv table : Table[String, V]
  priv mut index : Int
}

///|
/// Advance the cursor, or report the generation's end.
pub fn[V] NameCursor::next(self : NameCursor[V]) -> String? {
  match self.table.order.get(self.index) {
    None => None
    Some(name) => {
      self.index = self.index + 1
      Some(name)
    }
  }
}

///|
/// Collect the rest of this cursor's names.
pub fn[V] NameCursor::to_array(self : NameCursor[V]) -> Array[String] {
  let names : Array[String] = []
  while self.next() is Some(name) {
    names.push(name)
  }
  names
}

///|
/// A live cursor over one table generation, yielding values in insertion order.
/// Source: `store.ts:90-96` `values` and `store.ts:135-141` `AnonymousEntries
/// .values`.
pub struct ValueCursor[K, V] {
  priv table : Table[K, V]
  priv mut index : Int
}

///|
/// Advance the cursor, or report the generation's end.
pub fn[K : Eq + Hash, V] ValueCursor::next(self : ValueCursor[K, V]) -> V? {
  match self.table.order.get(self.index) {
    None => None
    Some(key) => {
      self.index = self.index + 1
      self.table.get(key)
    }
  }
}

///|
/// Collect the rest of this cursor's values.
pub fn[K : Eq + Hash, V] ValueCursor::to_array(
  self : ValueCursor[K, V],
) -> Array[V] {
  let values : Array[V] = []
  while self.next() is Some(value) {
    values.push(value)
  }
  values
}

///|
/// Insertion-ordered named entries with caller-owned duplicate diagnostics.
/// Source: `store.ts:23-105` `NamedEntries`.
///
/// Values are borrowed. A cursor is live within one nonempty table generation;
/// draining the table detaches it from later insertions. Each successful
/// insertion returns an idempotent undo for that exact entry.
pub struct NamedEntries[V] {
  priv duplicate_error : (String) -> String
  priv mut table : Table[String, V]
}

///|
/// Create an empty named table.
/// Source: `store.ts:33-35` — the duplicate diagnostic is the caller's, so the
/// message a rejected insert reports is theirs too.
pub fn[V] NamedEntries::new(
  duplicate_error : (String) -> String,
) -> NamedEntries[V] {
  { duplicate_error, table: Table::new(), }
}

///|
/// Insert one unique name.
/// Source: `store.ts:37-54` `insert` — a duplicate reports the caller's
/// diagnostic, and the undo removes only this insertion, twice if asked.
pub fn[V] NamedEntries::insert(
  self : NamedEntries[V],
  name : String,
  value : V,
) -> Result[@cordis.Disposable, String] {
  if self.table.contains(name) {
    return Err((self.duplicate_error)(name))
  }
  let table = self.table
  table.insert(name, value)
  let mut active = true
  let undo = fn() {
    if !active {
      return
    }
    active = false
    let _ = table.remove(name)
    // `store.ts:52`: a drained table is entered as a new generation, which is
    // what detaches the cursors opened on the old one. The identity test keeps
    // a late undo from discarding entries inserted since the drain.
    if table.is_empty() && self.table.id == table.id {
      self.table = Table::new()
    }
  }
  Ok(undo)
}

///|
/// Read one named value.
/// Source: `store.ts:56-63` `get` — `None` when absent.
pub fn[V] NamedEntries::get(self : NamedEntries[V], name : String) -> V? {
  self.table.get(name)
}

///|
/// Test one name for membership.
/// Source: `store.ts:65-72` `has`.
pub fn[V] NamedEntries::has(self : NamedEntries[V], name : String) -> Bool {
  self.table.contains(name)
}

///|
/// Iterate live names in insertion order.
/// Source: `store.ts:74-80` `keys`.
pub fn[V] NamedEntries::keys(self : NamedEntries[V]) -> NameCursor[V] {
  { table: self.table, index: 0, }
}

///|
/// Iterate live entries in insertion order.
/// Source: `store.ts:82-88` `entries`.
pub fn[V] NamedEntries::entries(self : NamedEntries[V]) -> EntryCursor[V] {
  { table: self.table, index: 0, }
}

///|
/// Iterate live values in insertion order.
/// Source: `store.ts:90-96` `values`.
pub fn[V] NamedEntries::values(
  self : NamedEntries[V],
) -> ValueCursor[String, V] {
  { table: self.table, index: 0, }
}

///|
/// Test whether this table has no entries.
/// Source: `store.ts:98-104` `isEmpty`.
pub fn[V] NamedEntries::is_empty(self : NamedEntries[V]) -> Bool {
  self.table.is_empty()
}

///|
/// Insertion-ordered anonymous entries with independent registration identity.
/// Source: `store.ts:107-150` `AnonymousEntries`. Equal values remain separate
/// registrations: the minted key below is that identity, and the undo names it.
pub struct AnonymousEntries[V] {
  priv mut table : Table[Int, V]
  priv mut next_key : Int
}

///|
/// Create an empty anonymous table.
pub fn[V] AnonymousEntries::new() -> AnonymousEntries[V] {
  { table: Table::new(), next_key: 0, }
}

///|
/// Append one independently owned value.
/// Source: `store.ts:117-133` `append` — `Symbol()` becomes the next key, which
/// is unique within this table and nothing else.
pub fn[V] AnonymousEntries::append(
  self : AnonymousEntries[V],
  value : V,
) -> @cordis.Disposable {
  let key = self.next_key
  self.next_key = key + 1
  let table = self.table
  table.insert(key, value)
  let mut active = true
  let undo = fn() {
    if !active {
      return
    }
    active = false
    let _ = table.remove(key)
    if table.is_empty() && self.table.id == table.id {
      self.table = Table::new()
    }
  }
  undo
}

///|
/// Iterate live values in insertion order.
/// Source: `store.ts:135-141` `values`.
pub fn[V] AnonymousEntries::values(
  self : AnonymousEntries[V],
) -> ValueCursor[Int, V] {
  { table: self.table, index: 0, }
}

///|
/// Test whether this table has no entries.
/// Source: `store.ts:143-149` `isEmpty`.
pub fn[V] AnonymousEntries::is_empty(self : AnonymousEntries[V]) -> Bool {
  self.table.is_empty()
}

///|
/// One scope's aggregate contribution to a registry.
/// Source: `store.ts:11-15` `ScopeLayer` — TS declares a one-method interface
/// each host layer implements; the trait is that contract, and whole-layer
/// emptiness is what lets `ScopedLayers` reclaim scoped state without discarding
/// a sibling table.
pub(open) trait ScopeLayer {
  fn is_empty(Self) -> Bool
}

///|
/// Own the global and exact-scope layers for one registry.
/// Source: `store.ts:152-267` `ScopedLayers`.
///
/// Reads never create scoped layers. Registrations derive both visibility and
/// effect ownership from the supplied Cordis context, collect undo before
/// notification, and reclaim only a completely empty aggregate layer.
pub struct ScopedLayers[L] {
  priv create_layer : (ScopeKey?) -> Result[L, String]
  priv on_change : () -> Result[Unit, String]
  priv scoped : Map[ScopeKey, L]
  priv global : L
}

///|
/// Build the layers, constructing the context-global layer eagerly.
/// Source: `store.ts:165-170` — the constructor calls `createLayer(undefined)`
/// at once, so a registry's global layer exists before its first read; a factory
/// that fails reports the failure instead of leaving a half-built registry.
pub fn[L] ScopedLayers::new(
  create_layer : (ScopeKey?) -> Result[L, String],
  on_change : () -> Result[Unit, String],
) -> Result[ScopedLayers[L], String] {
  match create_layer(None) {
    Err(message) => Err(message)
    Ok(global) => Ok({ create_layer, on_change, scoped: Map([]), global, })
  }
}

///|
/// The eagerly constructed context-global layer.
/// Source: `store.ts:160-161` `readonly global`.
pub fn[L] ScopedLayers::global(self : ScopedLayers[L]) -> L {
  self.global
}

///|
/// Read an existing exact-scope overlay.
/// Source: `store.ts:172-183` `peek` — deliberately chain-blind: callers
/// addressing one scope's OWN contributions (its restrictions, its guards) must
/// not silently pick up an ancestor's. Reads never create a layer, and
/// `undefined` denotes no overlay rather than the global one.
pub fn[L] ScopedLayers::peek(self : ScopedLayers[L], scope : ScopeKey?) -> L? {
  match scope {
    None => None
    Some(key) => self.scoped.get(key)
  }
}

///|
/// Existing overlays along the scope's parent chain, farthest ancestor first and
/// the exact scope last, so a caller layering them in order gives the nearest
/// scope the final word.
/// Source: `store.ts:185-199` `chainLayers` — absent overlays are skipped.
pub fn[L] ScopedLayers::chain_layers(
  self : ScopedLayers[L],
  scope : ScopeKey?,
) -> Array[L] {
  let chain = scope_chain_of(scope)
  let layers : Array[L] = []
  let mut index = chain.length() - 1
  while index >= 0 {
    match self.scoped.get(chain[index]) {
      Some(layer) => layers.push(layer)
      None => ()
    }
    index = index - 1
  }
  layers
}

///|
/// Materialize global named entries followed by scope-chain shadows, farthest
/// ancestor first, so the nearest scope's entry wins a name.
/// Source: `store.ts:201-217` `merge` — the result is insertion-ordered and
/// rewriting a shadowed name keeps its original position, exactly as `Map.set`
/// does in JS.
pub fn[L, V] ScopedLayers::merge(
  self : ScopedLayers[L],
  scope : ScopeKey?,
  pick : (L) -> NamedEntries[V],
) -> Map[String, V] {
  let merged : Map[String, V] = Map([])
  for entry in pick(self.global).entries().to_array() {
    merged[entry.0] = entry.1
  }
  for layer in self.chain_layers(scope) {
    for entry in pick(layer).entries().to_array() {
      merged[entry.0] = entry.1
    }
  }
  merged
}

///|
/// Attach one synchronous layer mutation to its registration context.
/// Source: `store.ts:219-266` `effect`.
///
/// `ctx` determines both scope visibility and effect ownership: the layer is
/// resolved from the context's tag (and created on first use, for a scoped
/// registration), and the undo is registered through the context's own
/// `effect`, whose disposer is what this returns.
///
/// TS writes the body as a generator, which is why a throwing factory, action or
/// notification rolls the registration back. Here the body records its outcome
/// in `outcome` and the rollback steps the generator's unwind performed run
/// inline.
pub fn[L : ScopeLayer, V] ScopedLayers::effect(
  self : ScopedLayers[L],
  ctx : @cordis.Context[V],
  action : (L) -> Result[@cordis.Disposable, String],
  notify? : Bool = true,
) -> Result[@cordis.Disposable, String] {
  let scope = scope_of(ctx)
  let outcome : Ref[Result[Unit, String]] = { val: Ok(()), }
  let dispose = ctx.effect(fn(inner) {
    // `store.ts:234-247`: resolve the layer, creating an exact-scope one on
    // first use. The eager global layer is never created here.
    let mut created = false
    let layer = match scope {
      None => self.global
      Some(key) =>
        match self.scoped.get(key) {
          Some(existing) => existing
          None =>
            match (self.create_layer)(Some(key)) {
              Err(message) => {
                // A factory that failed inserted nothing, so there is no layer
                // to reclaim.
                outcome.val = Err(message)
                return
              }
              Ok(fresh) => {
                self.scoped[key] = fresh
                created = true
                fresh
              }
            }
        }
    }
    let undo = match action(layer) {
      Err(message) => {
        // `store.ts:252-255`: a failed action reclaims the layer this
        // registration just created, and only while it is still empty.
        match scope {
          Some(key) =>
            if created && layer.is_empty() {
              let _ = self.scoped.remove(key)
            }
          None => ()
        }
        outcome.val = Err(message)
        return
      }
      Ok(undo) => undo
    }
    // `store.ts:257-261`: on disposal the undo runs, the layer is reclaimed once
    // it is empty, and the change is reported.
    let mut live = true
    let settle = fn() {
      if live {
        live = false
        undo()
        match scope {
          Some(key) => if layer.is_empty() { let _ = self.scoped.remove(key) }
          None => ()
        }
        if notify {
          let _ = (self.on_change)()
        }
      }
    }
    inner.push(settle)
    if notify {
      match (self.on_change)() {
        Ok(_) => outcome.val = Ok(())
        Err(message) => {
          // `store.ts:262-263`: a notification that failed rolls the
          // registration back through the very disposer it just collected,
          // which reclaims the layer and reports the change again.
          settle()
          outcome.val = Err(message)
        }
      }
    } else {
      outcome.val = Ok(())
    }
  })
  match outcome.val {
    Ok(_) => Ok(dispose)
    Err(message) => Err(message)
  }
}
