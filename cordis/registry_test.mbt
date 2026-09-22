// Blackbox tests for the cordis service registry: the store itself and the
// dependency declarations plugins use to require services.
//
// Each case names its source in `deepseek-harness/vendor/cordis/src/registry.ts`
// (the `Inject` declaration contract) or `.../reflect.ts` (the store behind
// `ctx.get` / `ctx.set` / `ctx.provide`).

///|
test "the array inject form normalizes to names without config (registry.ts:71-88)" {
  let resolved = @cordis.Inject::Names(["tools", "llm"]).resolve()
  let expected : Array[(String, @cordis.Config?)] = [
    ("tools", None),
    ("llm", None),
  ]
  assert_eq(resolved, expected)
}

///|
test "the object inject form keeps its intercept config (registry.ts:71-88)" {
  let config = @cordis.Config::of([("model", "m")])
  let inject = @cordis.Inject::Configs([("llm", Some(config)), ("tools", None)])
  let expected : Array[(String, @cordis.Config?)] = [
    ("llm", Some(config)),
    ("tools", None),
  ]
  assert_eq(inject.resolve(), expected)
  // `names` keeps the declaration order of the object form.
  assert_eq(inject.names(), ["llm", "tools"])
}

///|
test "the service store keys implementations by isolation label (reflect.ts:209, 237-243)" {
  let store : @cordis.ServiceStore[TestService] = @cordis.ServiceStore::new()
  assert_eq(store.size(), 0)
  assert_false(store.contains("scope"))
  assert_true(store.provide("scope", "tools", Tools(1), 1) is Ok(_))
  assert_eq(store.size(), 1)
  assert_true(store.contains("scope"))
  assert_eq(store.get("scope"), Some(Tools(1)))
  // Another label is another scope, not another key of the same one.
  assert_eq(store.get("other"), None)
  store.remove("scope")
  assert_eq(store.get("scope"), None)
  assert_false(store.contains("scope"))
}

///|
test "a duplicate provide reports the holding owner (reflect.ts:289-291)" {
  let store : @cordis.ServiceStore[TestService] = @cordis.ServiceStore::new()
  let _ = store.provide("scope", "tools", Tools(1), 7)
  assert_eq(
    store.provide("scope", "tools", Tools(2), 8),
    Err(@cordis.AlreadyProvided("tools", 7)),
  )
}

///|
test "set only accepts the owner that provided the service (reflect.ts:254-265)" {
  let store : @cordis.ServiceStore[TestService] = @cordis.ServiceStore::new()
  assert_eq(
    store.set("scope", "tools", Tools(1), 1),
    Err(@cordis.NotProvided("tools")),
  )
  let _ = store.provide("scope", "tools", Tools(1), 7)
  assert_eq(
    store.set("scope", "tools", Tools(2), 8),
    Err(@cordis.NotOwner("tools")),
  )
  assert_eq(store.set("scope", "tools", Tools(3), 7), Ok(()))
  assert_eq(store.get("scope"), Some(Tools(3)))
}

///|
test "the store reports availability through the service predicate (service.ts:14-15, fiber.ts:597-609)" {
  let store : @cordis.ServiceStore[TestService] = @cordis.ServiceStore::new()
  // An unregistered label is never available.
  assert_false(store.available("scope"))
  // A service without a predicate is available as soon as it is registered.
  let _ = store.provide("plain", "tools", Tools(1), 1)
  assert_true(store.available("plain"))
  // A service with a predicate follows it.
  let mut ready = false
  let _ = store.provide("gated", "llm", Logger("l"), 1, check=fn() { ready })
  assert_false(store.available("gated"))
  ready = true
  assert_true(store.available("gated"))
}

///|
test "a config merges shallowly with the last writer winning (service.ts:100)" {
  let base = @cordis.Config::of([("a", "base"), ("b", "base")])
  let merged = base.merge(@cordis.Config::of([("b", "head")]))
  assert_eq(merged.size(), 2)
  assert_eq(merged.get("a"), Some("base"))
  assert_eq(merged.get("b"), Some("head"))
  assert_eq(merged.entries().length(), 2)
  // A repeated key inside one literal also keeps its last value, and the empty
  // config merges nothing.
  assert_eq(@cordis.Config::of([("a", "1"), ("a", "2")]).get("a"), Some("2"))
  assert_eq(@cordis.Config::empty().size(), 0)
  assert_eq(@cordis.Config::empty().get("a"), None)
  assert_eq(base.merge(@cordis.Config::empty()), base)
}
