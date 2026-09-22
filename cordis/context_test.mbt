// Blackbox tests for the cordis context: service resolution, scoping,
// reversible effects, and dependency declarations.
//
// Each case names its source: one of the five ideas in
// `deepseek-harness/docs/cordis-primer.md:7-13`, or the TS original in
// `deepseek-harness/vendor/cordis/src/{context,reflect,service,fiber}.ts`. The
// primer is authoritative for the ideas, the TS source for the mechanics.

///|
/// The host's service value type for these tests: one enum covering the
/// heterogeneous services a context holds, which is how the port replaces TS's
/// `any` service values.
enum TestService {
  Logger(String)
  Tools(Int)
} derive(Eq, Debug)

///|
/// Unwrap a registration that the test expects to succeed.
fn unwrap_ok(
  result : Result[@cordis.Disposable, @cordis.RegistryError],
) -> @cordis.Disposable {
  match result {
    Ok(dispose) => dispose
    Err(_) => abort("expected the registration to succeed")
  }
}

///|
test "a context is a repository of services addressed by key (primer:10)" {
  let ctx : @cordis.Context[TestService] = @cordis.Context::new()
  assert_false(ctx.has("tools"))
  let _ = unwrap_ok(ctx.provide("tools", Tools(1)))
  assert_true(ctx.has("tools"))
  assert_eq(ctx.get("tools"), Some(Tools(1)))
  // Another key is a different service, and an unprovided one reads as absent.
  assert_eq(ctx.get("llm"), None)
}

///|
test "provide is a reversible effect: unloading the owner unregisters it (primer:13, reflect.ts:297-303)" {
  let ctx : @cordis.Context[TestService] = @cordis.Context::new()
  let _ = unwrap_ok(ctx.provide("tools", Tools(1)))
  ctx.dispose()
  assert_false(ctx.has("tools"))
  assert_eq(ctx.get("tools"), None)
}

///|
test "the disposer provide returns unregisters early and only once (reflect.ts:297-303)" {
  let ctx : @cordis.Context[TestService] = @cordis.Context::new()
  let dispose = unwrap_ok(ctx.provide("tools", Tools(1)))
  dispose()
  assert_eq(ctx.get("tools"), None)
  // A second call is a no-op, and the owner no longer holds the registration.
  dispose()
  ctx.dispose()
  assert_eq(ctx.get("tools"), None)
}

///|
test "a second provide for the same scope is rejected and names the holder (reflect.ts:289-291)" {
  let ctx : @cordis.Context[TestService] = @cordis.Context::new()
  let dispose = unwrap_ok(ctx.provide("tools", Tools(1)))
  match ctx.provide("tools", Tools(2)) {
    Ok(_) => abort("a duplicate provide should be rejected")
    Err(error) =>
      match error {
        @cordis.AlreadyProvided(name, _) => assert_eq(name, "tools")
        _ => abort("expected AlreadyProvided")
      }
  }
  // The rejected registration leaves the live one alone.
  assert_eq(ctx.get("tools"), Some(Tools(1)))
  dispose()
  assert_eq(ctx.get("tools"), None)
}

///|
test "set overwrites the value the providing owner registered (reflect.ts:254-265)" {
  let ctx : @cordis.Context[TestService] = @cordis.Context::new()
  let _ = unwrap_ok(ctx.provide("tools", Tools(1)))
  assert_true(ctx.set("tools", Tools(2)) is Ok(_))
  assert_eq(ctx.get("tools"), Some(Tools(2)))
}

///|
test "set without provide is rejected (reflect.ts:257-259)" {
  let ctx : @cordis.Context[TestService] = @cordis.Context::new()
  assert_eq(ctx.set("tools", Tools(1)), Err(@cordis.NotProvided("tools")))
}

///|
test "isolate resolves a service within its own label (primer:10, context.ts:121-125)" {
  let ctx : @cordis.Context[TestService] = @cordis.Context::new()
  let isolated = ctx.isolate("tools")
  let _ = unwrap_ok(isolated.provide("tools", Tools(7)))
  assert_eq(isolated.get("tools"), Some(Tools(7)))
  // The parent resolves `tools` to a different scope, so it sees nothing —
  // and may still provide its own implementation.
  assert_eq(ctx.get("tools"), None)
  let _ = unwrap_ok(ctx.provide("tools", Tools(1)))
  assert_eq(ctx.get("tools"), Some(Tools(1)))
  assert_eq(isolated.get("tools"), Some(Tools(7)))
}

///|
test "each isolate call opens its own scope (context.ts:121-125)" {
  let ctx : @cordis.Context[TestService] = @cordis.Context::new()
  let left = ctx.isolate("tools")
  let right = ctx.isolate("tools")
  let _ = unwrap_ok(left.provide("tools", Tools(1)))
  assert_eq(left.get("tools"), Some(Tools(1)))
  // The default label is fresh per call, so the sibling branch is untouched.
  assert_eq(right.get("tools"), None)
}

///|
test "isolate joins two scopes that share a label (context.ts:115-119)" {
  let ctx : @cordis.Context[TestService] = @cordis.Context::new()
  let left = ctx.isolate("tools", label="shared")
  let right = ctx.isolate("tools", label="shared")
  let _ = unwrap_ok(left.provide("tools", Tools(3)))
  assert_eq(right.get("tools"), Some(Tools(3)))
  // A different label is a different scope.
  assert_eq(ctx.isolate("tools", label="elsewhere").get("tools"), None)
}

///|
test "a label allocated on the root is visible to every descendant (context.ts:122, reflect.ts:286)" {
  let ctx : @cordis.Context[TestService] = @cordis.Context::new()
  // The sibling branch is created before `tools` has a label, and isolates
  // another name, so nothing in its own link shadows the root's later
  // allocation — the `Object.create` prototype lookup the scope chain stands
  // in for.
  let sibling = ctx.isolate("llm")
  // The allocation happens from a deeper context, but lands on the root scope,
  // so the whole tree resolves `tools` to it.
  let _ = unwrap_ok(ctx.isolate("agents").provide("tools", Tools(1)))
  assert_eq(sibling.get("tools"), Some(Tools(1)))
  assert_eq(ctx.get("tools"), Some(Tools(1)))
}

///|
test "extend inherits the parent's services and scopes (context.ts:99-107)" {
  let ctx : @cordis.Context[TestService] = @cordis.Context::new()
  let _ = unwrap_ok(ctx.provide("tools", Tools(1)))
  let child = ctx.extend_scope()
  assert_eq(child.get("tools"), Some(Tools(1)))
  // The child shares the store and the owner, so a registration it makes is
  // the parent's too.
  let _ = unwrap_ok(child.provide("llm", Logger("l")))
  assert_eq(ctx.get("llm"), Some(Logger("l")))
  ctx.dispose()
  assert_eq(child.get("llm"), None)
}

///|
test "intercept config merges from the root down, base first and head last (service.ts:86-102)" {
  let ctx : @cordis.Context[TestService] = @cordis.Context::new()
  let outer = ctx.intercept(
    "tools",
    @cordis.Config::of([("a", "outer"), ("b", "outer")]),
  )
  let inner = outer.intercept("tools", @cordis.Config::of([("b", "inner")]))
  // Ancestors apply first, so the nearer entry wins a shared key.
  assert_eq(
    inner.resolve_config("tools"),
    @cordis.Config::of([("a", "outer"), ("b", "inner")]),
  )
  // `base` is the lowest precedence, `head` the highest.
  assert_eq(
    inner.resolve_config("tools", base=@cordis.Config::of([("a", "base")])),
    @cordis.Config::of([("a", "outer"), ("b", "inner")]),
  )
  assert_eq(
    inner.resolve_config("tools", head=@cordis.Config::of([("b", "head")])),
    @cordis.Config::of([("a", "outer"), ("b", "head")]),
  )
  // Another service name has no intercept config, and the parent context is
  // not affected by the entries a child added.
  assert_eq(inner.resolve_config("llm"), @cordis.Config::empty())
  assert_eq(ctx.resolve_config("tools"), @cordis.Config::empty())
}

///|
test "an effect unwinds its registrations in reverse order (primer:13, primer:45)" {
  let ctx : @cordis.Context[TestService] = @cordis.Context::new()
  let order : Array[String] = []
  let mut collected = 0
  let _ = ctx.effect(fn(scope) {
    scope.push(fn() { order.push("first") })
    scope.push(fn() { order.push("second") })
    scope.push(fn() { order.push("third") })
    collected = scope.size()
  })
  assert_eq(collected, 3)
  assert_eq(order, [])
  ctx.dispose()
  assert_eq(order, ["third", "second", "first"])
}

///|
test "sibling effects unwind newest first (primer:45, utils.ts:27-31)" {
  let ctx : @cordis.Context[TestService] = @cordis.Context::new()
  let order : Array[String] = []
  let _ = ctx.effect(fn(scope) { scope.push(fn() { order.push("older") }) })
  let _ = ctx.effect(fn(scope) { scope.push(fn() { order.push("newer") }) })
  ctx.dispose()
  assert_eq(order, ["newer", "older"])
}

///|
test "an effect disposer is single-shot and releases its registrations (fiber.ts:444-446)" {
  let ctx : @cordis.Context[TestService] = @cordis.Context::new()
  let order : Array[String] = []
  let dispose = ctx.effect(fn(scope) {
    scope.push(fn() { order.push("a") })
    scope.push(fn() { order.push("b") })
  })
  dispose()
  assert_eq(order, ["b", "a"])
  // Calling it again, or unloading the owner, does not re-run anything.
  dispose()
  ctx.dispose()
  assert_eq(order, ["b", "a"])
}

///|
test "an effect can register a nested effect that unwinds with it (primer:45)" {
  let ctx : @cordis.Context[TestService] = @cordis.Context::new()
  let order : Array[String] = []
  let _ = ctx.effect(fn(scope) {
    scope.push(fn() { order.push("outer") })
    let inner = ctx.effect(fn(inner_scope) {
      inner_scope.push(fn() { order.push("inner") })
    })
    scope.push(inner)
  })
  ctx.dispose()
  assert_eq(order, ["inner", "outer"])
}

///|
test "missing reports the unsatisfied dependencies in declaration order (primer:11)" {
  let ctx : @cordis.Context[TestService] = @cordis.Context::new()
  let _ = unwrap_ok(ctx.provide("llm", Logger("l")))
  let inject = @cordis.Inject::Names(["llm", "tools", "agents"])
  assert_eq(ctx.missing(inject), ["tools", "agents"])
  let _ = unwrap_ok(ctx.provide("tools", Tools(1)))
  assert_eq(ctx.missing(inject), ["agents"])
}

///|
test "an availability predicate gates whether a dependency is satisfied (service.ts:14-15, fiber.ts:597-609)" {
  let ctx : @cordis.Context[TestService] = @cordis.Context::new()
  let mut ready = false
  let _ = unwrap_ok(ctx.provide("tools", Tools(1), check=fn() { ready }))
  // The service is registered and readable, but a dependent waits.
  assert_eq(ctx.get("tools"), Some(Tools(1)))
  assert_eq(ctx.missing(@cordis.Inject::Names(["tools"])), ["tools"])
  ready = true
  assert_eq(ctx.missing(@cordis.Inject::Names(["tools"])), [])
}

///|
test "require fails fast where the fiber would wait (primer:11, reflect.ts:159-161)" {
  let ctx : @cordis.Context[TestService] = @cordis.Context::new()
  assert_eq(
    ctx.require(@cordis.Inject::Names(["tools"])),
    Err(@cordis.MissingDependency("tools")),
  )
  let _ = unwrap_ok(ctx.provide("tools", Tools(1)))
  assert_true(ctx.require(@cordis.Inject::Names(["tools"])) is Ok(_))
  // The object form declares the same dependency.
  assert_true(ctx.require(@cordis.Inject::Configs([("tools", None)])) is Ok(_))
}

///|
test "same_scope compares the labels a name resolves to (service.ts:61-63)" {
  let ctx : @cordis.Context[TestService] = @cordis.Context::new()
  assert_true(ctx.same_scope(ctx.extend_scope(), "tools"))
  assert_false(ctx.same_scope(ctx.isolate("tools"), "tools"))
  // Isolating one name leaves the others alone.
  assert_true(ctx.same_scope(ctx.isolate("tools"), "llm"))
  // Two contexts that pass the same label join one scope.
  let left = ctx.isolate("tools", label="shared")
  let right = ctx.isolate("tools", label="shared")
  assert_true(left.same_scope(right, "tools"))
  assert_false(left.same_scope(ctx.isolate("tools"), "tools"))
}
