// Whitebox tests for the fiber's internals: the dependency epoch, the state
// each epoch/error/uid combination implies, and the disposal stack the unload
// drains.
//
// These read private fields on purpose — the blackbox suite in `fiber_test.mbt`
// covers the same behaviour through the public surface, and these pin the
// invariants that surface is built from. Sources are the TS original in
// `deepseek-harness/vendor/cordis/src/fiber.ts`.

///|
/// The service value type for the whitebox tests.
enum WbService {
  N(Int)
} derive(Eq, Debug)

///|
/// Mount a plugin, failing the test when the mount itself is rejected.
fn wb_mount(
  ctx : Context[WbService],
  plugin : Plugin[WbService],
) -> Fiber[WbService] {
  match ctx.registry().plugin(ctx, plugin) {
    Ok(fiber) => fiber
    Err(_) => abort("expected the mount to succeed")
  }
}

///|
test "the dependency epoch names each satisfied provider, and is INACTIVE when one is missing (fiber.ts:611-623)" {
  let ctx : Context[WbService] = Context::new()
  let plugin = Plugin::new(
    "dependent",
    fn(_ctx, _config) {  },
    inject=Inject::Names(["svc"]),
  )
  let fiber = wb_mount(ctx, plugin)
  assert_eq(fiber.epoch.val, inactive_epoch)
  assert_eq(fiber.derived_state(), Pending)
  // The epoch is the provider's owner id, so a different provider produces a
  // different epoch and therefore reloads the dependent.
  let provider = ctx.owner.id
  let _ = ctx.provide("svc", N(1))
  assert_eq(ctx.get("svc"), Some(N(1)))
  assert_eq(fiber.epoch.val, ":" + provider.to_string())
  assert_eq(fiber.derived_state(), Active)
}

///|
test "the derived state follows uid, then error, then epoch (fiber.ts:574-579)" {
  let ctx : Context[WbService] = Context::new()
  let fiber = wb_mount(ctx, Plugin::new("plain", fn(_ctx, _config) {  }))
  assert_eq(fiber.derived_state(), Active)
  // A recorded error wins over a satisfied epoch.
  fiber.error.val = Some(Startup("boom"))
  assert_eq(fiber.derived_state(), Failed)
  fiber.error.val = None
  // A cleared uid wins over everything.
  fiber.uid.val = None
  assert_eq(fiber.derived_state(), Disposed)
}

///|
test "the load snapshot is taken before the plugin body runs (fiber.ts:647)" {
  let ctx : Context[WbService] = Context::new()
  let fiber = wb_mount(
    ctx,
    Plugin::new("self-providing", fn(ctx, _config) {
      let _ = ctx.provide("own", N(2))
    }),
  )
  // The fiber provides `own`, but its own dependency snapshot is empty: a
  // service is not a dependency of the fiber that registers it.
  assert_eq(fiber.checked.length(), 0)
  match fiber.store.val {
    None => abort("expected the fiber to be loaded")
    Some(snapshot) => assert_eq(snapshot.length(), 0)
  }
  // Unloading drops the snapshot, so a `store` read after the fact reports the
  // fiber as not loaded (fiber.ts:687).
  fiber.dispose()
  assert_true(fiber.store.val is None)
}

///|
test "a dependency whose availability predicate rejects is not satisfied (fiber.ts:597-609)" {
  let ctx : Context[WbService] = Context::new()
  let mut ready = false
  let plugin = Plugin::new(
    "dependent",
    fn(_ctx, _config) {  },
    inject=Inject::Names(["svc"]),
  )
  let fiber = wb_mount(ctx, plugin)
  let _ = ctx.provide("svc", N(1), check=fn() { ready })
  // Registered, but the predicate rejects: the dependency is not satisfied, so
  // it never enters the checked set and the fiber keeps waiting.
  assert_false(fiber.checked.contains("svc"))
  assert_eq(fiber.epoch.val, inactive_epoch)
  // Flipping the predicate and notifying again satisfies it.
  ready = true
  ctx.registry().notify(["svc"], ctx)
  assert_true(fiber.checked.contains("svc"))
  assert_eq(fiber.derived_state(), Active)
}

///|
test "unloading drains the disposal stack and leaves it empty (fiber.ts:675-696)" {
  let ctx : Context[WbService] = Context::new()
  let order : Array[String] = []
  let fiber = wb_mount(
    ctx,
    Plugin::new("stacked", fn(ctx, _config) {
      let _ = ctx.effect(fn(scope) { scope.push(fn() { order.push("a") }) })
      let _ = ctx.effect(fn(scope) { scope.push(fn() { order.push("b") }) })
    }),
  )
  assert_eq(fiber.owner.disposers.length(), 2)
  fiber.dispose()
  assert_eq(order, ["b", "a"])
  // The stack was emptied, not merely walked: a reentrant teardown finds
  // nothing left to run.
  assert_eq(fiber.owner.disposers.length(), 0)
}

///|
test "the fiber's state and its context's state are one value (context.mbt Owner)" {
  let ctx : Context[WbService] = Context::new()
  let fiber = wb_mount(
    ctx,
    Plugin::new(
      "dependent",
      fn(_ctx, _config) {  },
      inject=Inject::Names(["svc"]),
    ),
  )
  assert_eq(fiber.ctx.state(), Pending)
  let _ = ctx.provide("svc", N(1))
  assert_eq(fiber.ctx.state(), Active)
  fiber.dispose()
  assert_eq(fiber.ctx.state(), Disposed)
}

///|
test "inject metadata is the lowest-precedence entry and stops at an isolation boundary (service.ts:99-112)" {
  let ctx : Context[WbService] = Context::new()
  let outer = ctx.intercept(
    "svc",
    Config::of([("mode", "outer"), ("only_outer", "yes")]),
  )
  let fiber = wb_mount(
    outer,
    Plugin::new(
      "consumer",
      fn(_ctx, _config) {  },
      inject=Inject::Configs([
        ("svc", Some(Config::of([("mode", "inject"), ("extra", "inject")]))),
        ("other", None),
      ]),
    ),
  )
  // rc.12: the ancestor `intercept` overrides the injected value, while a key
  // only the declaration sets still applies.
  assert_eq(
    fiber.ctx.resolve_config("svc"),
    Config::of([("mode", "outer"), ("only_outer", "yes"), ("extra", "inject")]),
  )
  // An intercept added at the fiber's own context wins over both.
  assert_eq(
    fiber.ctx
    .intercept("svc", Config::of([("extra", "inner")]))
    .resolve_config("svc")
    .get("extra"),
    Some("inner"),
  )
  // The isolation boundary drops the injected entry for the isolated name; the
  // enclosing context's intercept is still inherited.
  assert_eq(
    fiber.ctx.isolate("svc").resolve_config("svc"),
    Config::of([("mode", "outer"), ("only_outer", "yes")]),
  )
  // The enclosing context never sees the declaration.
  assert_eq(ctx.resolve_config("svc").get("extra"), None)
  // A declaration with no config contributes nothing.
  assert_eq(fiber.ctx.resolve_config("other"), Config::empty())
}
