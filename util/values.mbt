// Duplicate-install-safe JSON and immutable-value helpers.
//
// Ported from deepseek-harness `packages/util/values/src/index.ts` (308 lines,
// 0.2.1-rc.2).
//
// Deviations from the TS source, all deliberate:
// - The 0.2.1 `hasIntrinsicConstructor` rewrite (`index.ts:17-30`) is a
//   JavaScript realm check: it compares `Function.prototype.toString` output
//   against the running engine's native constructor representation. MoonBit
//   has no realms, native-code constructors, or `Function.prototype.toString`
//   introspection, so there is no counterpart to port; the port's typed `Json`
//   never carries foreign-realm values in the first place. The helper's only
//   callers are the `isJsonValue`/`snapshotJsonValue` plain-object and
//   array-prototype recognizers, whose JS motivation is recorded below.
// - The `export { PartialArguments, type LengthReadOptions }` re-export
//   (`index.ts:307-308`) needs no code here: the port lives in the same
//   package as `partial_json.mbt`, so both names are already `@util` members.
// - `JsonValue` is the built-in `Json` rather than a port-local enum. The port
//   already meets `Json` at every JSON boundary (see `llm/types.mbt`
//   `ToolSchema.parameters`), so a second JSON type would force a conversion at
//   each of them for no gain. The TS union
//   `null | boolean | number | string | JsonValue[] | { [key: string]: JsonValue }`
//   and `Json` are the same six cases.
// - Most of `walkJsonValue` has no counterpart. It exists because JavaScript is
//   dynamically typed and must reject, at runtime, the values a `JsonValue` type
//   cannot hold: `undefined`, functions, symbols, bigints, class instances and
//   other non-plain prototypes, foreign-realm intrinsics, sparse arrays, and
//   symbol-keyed or non-enumerable properties. A typed `Json` cannot carry any
//   of those, so the port keeps only what the type does NOT already enforce:
//   every number must be finite and not negative zero, and the tree must be
//   acyclic.
// - Cycles are still reachable: `Json` is an enum, but its `Array` and `Object`
//   payloads are MoonBit's mutable `Array` and `Map`, so a container can be made
//   to contain itself after construction. `index.ts:134`'s ancestor set is
//   therefore ported, keyed on the container payload's physical identity
//   (`physical_equal`) rather than on the boxed `Json` value.
// - `deepFreeze` is NOT ported; see the note on `snapshot_json_value`.
// - The TS walker is iterative only to survive the JavaScript engine's small
//   call stack (`index.ts:96`). The port recurses, which the MoonBit stack
//   accommodates for any tree a JSON document can produce; the deviation is
//   recorded rather than paid for with an explicit task stack.

///|
/// A value that round-trips through JSON without loss.
/// Source: `index.ts:4` `JsonValue`.
pub type JsonValue = Json

///|
/// Whether one JSON number survives a `JSON.stringify` round trip.
///
/// Source: `index.ts:129` — `!Number.isFinite(current) || Object.is(current, -0)`
/// rejects the value. `NaN` and both infinities stringify to `NaN`, `Infinity`
/// and `-Infinity`, which are not JSON; negative zero stringifies to `0`, which
/// parses back as positive zero.
fn lossless_number(value : Double) -> Bool {
  if value.is_nan() || value.is_inf() {
    return false
  }
  // `-0.0 == 0.0` holds in IEEE 754, so the sign is read back from the
  // reciprocal: `1.0 / -0.0` is negative infinity.
  !(value == 0.0 && 1.0 / value < 0.0)
}

///|
/// Whether two `Json` values are the same container, not merely equal ones.
///
/// `physical_equal` on the boxed `Json` compares the enum representation, which
/// is a fresh value for every `Json::array` / `Json::object` call; the payload
/// is what aliases.
fn same_container(left : Json, right : Json) -> Bool {
  match (left, right) {
    (Array(left_items), Array(right_items)) =>
      physical_equal(left_items, right_items)
    (Object(left_entries), Object(right_entries)) =>
      physical_equal(left_entries, right_entries)
    _ => false
  }
}

///|
/// Whether the container is already open on the current walk path, which makes
/// it a cycle. Source: `index.ts:134` `ancestors.has(current)`.
fn on_walk_path(ancestors : Array[Json], container : Json) -> Bool {
  for ancestor in ancestors {
    if same_container(ancestor, container) {
      return true
    }
  }
  false
}

///|
/// Walk one JSON value, rejecting what JSON cannot carry.
///
/// Source: `index.ts:72` `walkJsonValue`. The TS `detach` flag selects between
/// "test" (`false`, returns the value itself) and "snapshot" (`true`, returns a
/// detached copy); both reject the same values, so the port keeps one walker
/// with the same flag.
fn walk_json_value(
  value : Json,
  detach : Bool,
  ancestors : Array[Json],
) -> Json? {
  match value {
    Null | True | False | String(_) => Some(value)
    Number(number, ..) =>
      if lossless_number(number) {
        Some(value)
      } else {
        None
      }
    Array(items) => {
      if on_walk_path(ancestors, value) {
        return None
      }
      ancestors.push(value)
      let detached : Array[Json] = []
      let mut lossless = true
      for item in items {
        match walk_json_value(item, detach, ancestors) {
          Some(copied) => if detach { detached.push(copied) }
          None => {
            lossless = false
            break
          }
        }
      }
      let _ = ancestors.pop()
      if !lossless {
        None
      } else if detach {
        Some(Json::array(detached))
      } else {
        Some(value)
      }
    }
    Object(entries) => {
      if on_walk_path(ancestors, value) {
        return None
      }
      ancestors.push(value)
      let detached : Map[String, Json] = Map([])
      let mut lossless = true
      for key, item in entries {
        match walk_json_value(item, detach, ancestors) {
          Some(copied) => if detach { detached[key] = copied }
          None => {
            lossless = false
            break
          }
        }
      }
      let _ = ancestors.pop()
      if !lossless {
        None
      } else if detach {
        Some(Json::object(detached))
      } else {
        Some(value)
      }
    }
  }
}

///|
/// Validate and detach lossless JSON in one read per property.
///
/// Source: `index.ts:172` `snapshotJsonValue`. The detach is real in the port
/// because `Json`'s array and map payloads are mutable: the returned value
/// shares no container with the argument, so later mutation of the argument
/// cannot reach the snapshot. That is the job `deepFreeze` does in TS, and the
/// reason it has no separate counterpart here — the port replaces "freeze the
/// caller's graph in place" with "take a copy the caller cannot reach into".
pub fn snapshot_json_value(value : JsonValue) -> JsonValue? {
  walk_json_value(value, true, [])
}

///|
/// Test the same lossless JSON rules as `snapshot_json_value` without detaching.
/// Source: `index.ts:181` `isJsonValue`.
pub fn is_json_value(value : JsonValue) -> Bool {
  walk_json_value(value, false, []) is Some(_)
}

///|
/// Compare JSON-compatible values structurally.
///
/// Source: `index.ts:191` `deepEqualJson`. `Json`'s own `Eq` already has the
/// three properties the TS function is written out by hand to get: arrays
/// compare element-wise, objects compare key sets independently of insertion
/// order, and numbers compare by `Double` equality (so `NaN` differs from
/// itself and `-0` equals `0`, matching `===`). Delegating keeps one definition
/// of structural equality in the module.
pub fn deep_equal_json(left : JsonValue, right : JsonValue) -> Bool {
  left == right
}

///|
/// Mark an unreachable closed-union branch.
///
/// Source: `index.ts:12` `assertNever`. The TS signature takes `never`, so an
/// unhandled variant fails at the call site; MoonBit has no bottom type, so the
/// port takes the impossible value generically and renders it with `Debug`,
/// exactly as the TS body renders with `JSON.stringify`. A MoonBit `match` over
/// a closed enum is checked for exhaustiveness, so a call site only arises
/// where the port keeps an arm for a variant the type system cannot rule out —
/// the same place the TS code writes `default: assertNever(...)`.
pub fn[T : Debug] assert_never(value : T, context? : String) -> Unit {
  let label = match context {
    Some(text) => " in \{text}"
    None => ""
  }
  abort("unreachable variant\{label}: \{value.to_repr().to_string()}")
}

///|
/// Lookup by key with a strongly retained iterable set of associated values.
///
/// Ported from `index.ts:247` `WeakMapWithValues`. Two deviations:
///
/// - MoonBit has no weak references, so the key is held strongly. The TS
///   container already refuses to clean up on its own ("owners delete
///   associations or clear the container at lifecycle end"), so only the safety
///   net is lost: an owner that forgets `delete` leaks in the port where the
///   collector would have reclaimed it. Keys are therefore ids rather than
///   object identities, and the name says so.
/// - The TS container keeps a `Set<Value>` beside the `WeakMap<Key, Value>`,
///   which deduplicates equal values shared by two keys. The port keys a single
///   `Map[K, V]`, so the documented caller contract — each value belongs to one
///   key — is what keeps `values()` identical; a value shared by two keys is
///   yielded twice instead of once.
///
/// `Map` preserves insertion order across an update of an existing key, which is
/// what makes `values()` the "live strongly retained values in insertion order"
/// the TS field documents.
pub(all) struct KeyedValues[K, V] {
  /// Private: the container is reachable only through the methods below.
  priv entries : Map[K, V]
}

///|
/// An empty container. Source: `index.ts:248` — a fresh `WeakMap` and `Set`.
pub fn[K : Hash + Eq, V] KeyedValues::new() -> KeyedValues[K, V] {
  { entries: Map([]), }
}

///|
/// Read the value associated with a key.
/// Source: `index.ts:258` `WeakMapWithValues.get`.
pub fn[K : Hash + Eq, V] KeyedValues::get(
  self : KeyedValues[K, V],
  key : K,
) -> V? {
  self.entries.get(key)
}

///|
/// Test whether a key has an association.
/// Source: `index.ts:267` `WeakMapWithValues.has`.
pub fn[K : Hash + Eq, V] KeyedValues::has(
  self : KeyedValues[K, V],
  key : K,
) -> Bool {
  self.entries.contains(key)
}

///|
/// Associate one key with one caller-unique value, dropping the value the key
/// held before. Source: `index.ts:277` `WeakMapWithValues.set` — re-setting the
/// same value is a no-op there, and is one here too, since the entry it would
/// overwrite is already that value.
pub fn[K : Hash + Eq, V] KeyedValues::set(
  self : KeyedValues[K, V],
  key : K,
  value : V,
) -> Unit {
  self.entries[key] = value
}

///|
/// Remove one association.
/// Source: `index.ts:293` `WeakMapWithValues.delete`.
pub fn[K : Hash + Eq, V] KeyedValues::delete(
  self : KeyedValues[K, V],
  key : K,
) -> Bool {
  if !self.entries.contains(key) {
    return false
  }
  self.entries.remove(key)
  true
}

///|
/// Remove every association.
/// Source: `index.ts:302` `WeakMapWithValues.clear`.
pub fn[K, V] KeyedValues::clear(self : KeyedValues[K, V]) -> Unit {
  self.entries.clear()
}

///|
/// Live strongly retained values in insertion order.
/// Source: `index.ts:251` `WeakMapWithValues.values`.
pub fn[K, V] KeyedValues::values(self : KeyedValues[K, V]) -> Array[V] {
  let values : Array[V] = []
  for _, value in self.entries {
    values.push(value)
  }
  values
}

///|
/// Number of live associations.
pub fn[K, V] KeyedValues::length(self : KeyedValues[K, V]) -> Int {
  self.entries.length()
}
