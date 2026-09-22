// Blackbox tests for the cordis service record: registration, the isolation
// filter, and intercept-config resolution.
//
// Each case names its source in `deepseek-harness/vendor/cordis/src/service.ts`.

///|
test "a service registers itself under its name (service.ts:42-59)" {
  let ctx : @cordis.Context[TestService] = @cordis.Context::new()
  let service = @cordis.Service::new(ctx, "tools")
  assert_eq(service.name(), "tools")
  let dispose = match service.register(Tools(1)) {
    Ok(dispose) => dispose
    Err(_) => abort("expected the registration to succeed")
  }
  assert_eq(ctx.get("tools"), Some(Tools(1)))
  assert_eq(service.ctx().get("tools"), Some(Tools(1)))
  // The registration is reversible through the disposer it hands back.
  dispose()
  assert_eq(ctx.get("tools"), None)
}

///|
test "a service filter matches only the scope it was created in (service.ts:61-63)" {
  let ctx : @cordis.Context[TestService] = @cordis.Context::new()
  let service = @cordis.Service::new(ctx, "tools")
  assert_true(service.filter(ctx))
  // A derived child context is still the same scope.
  assert_true(service.filter(ctx.extend_scope()))
  // An isolated scope is not, while an unrelated name still is.
  assert_false(service.filter(ctx.isolate("tools")))
  assert_true(service.filter(ctx.isolate("llm")))
}

///|
test "a service resolves the intercept config of its own name (service.ts:86-102)" {
  let ctx : @cordis.Context[TestService] = @cordis.Context::new()
  let scoped = ctx.intercept("tools", @cordis.Config::of([("mode", "scoped")]))
  assert_eq(
    @cordis.Service::new(scoped, "tools").resolve_config(),
    @cordis.Config::of([("mode", "scoped")]),
  )
  // Another service name has no config, and an unscoped context has none
  // either.
  assert_eq(
    @cordis.Service::new(scoped, "llm").resolve_config(),
    @cordis.Config::empty(),
  )
  assert_eq(
    @cordis.Service::new(ctx, "tools").resolve_config(),
    @cordis.Config::empty(),
  )
  // `base` merges before every intercept entry, `head` after them.
  assert_eq(
    @cordis.Service::new(scoped, "tools").resolve_config(
      base=@cordis.Config::of([("mode", "base"), ("extra", "base")]),
      head=@cordis.Config::of([("extra", "head")]),
    ),
    @cordis.Config::of([("mode", "scoped"), ("extra", "head")]),
  )
}

///|
test "a service registers with an availability predicate (service.ts:14-15, fiber.ts:597-609)" {
  let ctx : @cordis.Context[TestService] = @cordis.Context::new()
  let service = @cordis.Service::new(ctx, "tools")
  let mut ready = false
  let _ = match service.register(Tools(1), check=fn() { ready }) {
    Ok(dispose) => dispose
    Err(_) => abort("expected the registration to succeed")
  }
  assert_eq(ctx.get("tools"), Some(Tools(1)))
  // A dependent waits until the predicate passes.
  assert_eq(ctx.missing(@cordis.Inject::Names(["tools"])), ["tools"])
  ready = true
  assert_eq(ctx.missing(@cordis.Inject::Names(["tools"])), [])
}
