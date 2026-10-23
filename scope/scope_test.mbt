// Blackbox tests for the scoped-context primitive: the minted scope tag, the
// carrier a scoped dispatch routes through, and the parent chain the two share.
//
// Each case names its source in
// `deepseek-harness/packages/core/scope/src/index.ts` and mirrors the matching
// case of `.../tests/scope.spec.ts`, which is the behavior list this file ports.
// The spec is authoritative for the behavior; the TS source for the mechanics.
//
// Upstream 0.2.1-rc.2 touched only `scope.spec.ts:207` in this spec, dropping
// one `as unknown as` cast step in a test-local emit shim (a stricter
// `Context` typing made the intermediate assertion unnecessary). No behavior
// changed and the port, which builds its dispatch receiver explicitly, is
// unaffected.

///|
/// The host's service value type for these tests. The port's contexts are typed
/// by the services they carry, and this primitive carries none of its own.
enum ScopeService {
  Marker(Int)
} derive(Eq, Debug)

///|
/// Unwrap a scope the test expects to mint.
fn unwrap_scope(
  result : Result[@scope.Scope[ScopeService], @scope.ScopeError],
) -> @scope.Scope[ScopeService] {
  match result {
    Ok(scope) => scope
    Err(_) => abort("expected the scope to be minted")
  }
}

///|
/// Report the error a scope operation the test expects to fail produced.
fn[T] expect_scope_error(
  result : Result[T, @scope.ScopeError],
) -> @scope.ScopeError {
  match result {
    Err(error) => error
    Ok(_) => abort("expected the scope operation to fail")
  }
}

///|
/// An event bus whose listeners are owned by contexts, which is what lets a
/// carrier's filter decide which of them a dispatch reaches.
fn scope_bus() -> @cordis.EventBus[String, @cordis.Context[ScopeService]] {
  @cordis.EventBus::new()
}

///|
test "a scope tags its context and every context derived from it, nearest first (index.ts:129-156; scope.spec.ts:24-39)" {
  let ctx : @cordis.Context[ScopeService] = @cordis.Context::new()
  let outer_key = @scope.ScopeKey::new()
  let inner_key = @scope.ScopeKey::new()
  let outer = unwrap_scope(@scope.create_scope(ctx, outer_key))
  let inner = unwrap_scope(@scope.create_scope(outer.ctx(), inner_key))

  assert_eq(@scope.scope_of(ctx), None)
  assert_eq(@scope.scope_of(outer.ctx()), Some(outer_key))
  // A derived context inherits the tag of the context it extends, which is the
  // nearest one on its chain.
  assert_eq(@scope.scope_of(outer.ctx().extend_scope()), Some(outer_key))
  assert_eq(@scope.scope_of(inner.ctx()), Some(inner_key))

  inner.dispose()
  outer.dispose()
}

///|
test "a registration made through the scoped context is visible to it and owned by the scope (index.ts:104-112, 129-147; README \"Mint a scope\")" {
  let ctx : @cordis.Context[ScopeService] = @cordis.Context::new()
  let scope = unwrap_scope(@scope.create_scope(ctx, @scope.ScopeKey::new()))
  let _ = match scope.ctx().provide("marker", Marker(1)) {
    Ok(dispose) => dispose
    Err(_) => abort("expected the scoped registration to succeed")
  }
  assert_eq(scope.ctx().get("marker"), Some(Marker(1)))

  // The registration's ownership is the scope's fiber, so disposing the scope
  // withdraws it — this is the half of the contract the tag alone cannot give.
  scope.dispose()
  assert_eq(scope.ctx().get("marker"), None)
  assert_eq(ctx.get("marker"), None)
}

///|
test "a scope is usable from the plugin body that mints it, before the mounting call returns (index.ts:137-147; scope.spec.ts:41-53)" {
  let ctx : @cordis.Context[ScopeService] = @cordis.Context::new()
  let events : Array[String] = []
  let minted : Ref[@scope.Scope[ScopeService]?] = { val: None, }
  let plugin : @cordis.Plugin[ScopeService] = @cordis.Plugin::new("mint", fn(
    inner,
    _config,
  ) {
    let scope = unwrap_scope(@scope.create_scope(inner, @scope.ScopeKey::new()))
    let _ = scope
      .ctx()
      .effect(fn(effects) { effects.push(fn() { events.push("disposed") }) })
    minted.val = Some(scope)
    events.push("registered")
  })
  let _ = ctx.registry().plugin(ctx, plugin)
  assert_eq(events, ["registered"])
  match minted.val {
    None => abort("expected the plugin body to mint a scope")
    Some(scope) => {
      scope.dispose()
      assert_eq(events, ["registered", "disposed"])
    }
  }
}

///|
test "repeat disposal and a raw disposal first settle one teardown, once (index.ts:110-118, 141-145; scope.spec.ts:55-72)" {
  let ctx : @cordis.Context[ScopeService] = @cordis.Context::new()
  let scope = unwrap_scope(@scope.create_scope(ctx, @scope.ScopeKey::new()))
  let events : Array[String] = []
  let _ = scope
    .ctx()
    .effect(fn(effects) { effects.push(fn() { events.push("disposed") }) })

  let raw = scope.raw_disposer()
  raw()
  scope.dispose()
  scope.dispose()
  assert_eq(events, ["disposed"])
}

///|
test "the raw disposer nests a scope in an ordered composite teardown (index.ts:108, 144; scope.spec.ts:74-89)" {
  let ctx : @cordis.Context[ScopeService] = @cordis.Context::new()
  let order : Array[String] = []
  let dispose = ctx.effect(fn(outer) {
    outer.push(fn() { order.push("outer") })
    let scope = unwrap_scope(@scope.create_scope(ctx, @scope.ScopeKey::new()))
    let _ = scope
      .ctx()
      .effect(fn(inner) { inner.push(fn() { order.push("scope") }) })
    // The scope's own teardown sits between the two siblings, which is what
    // handing out the raw disposer is for.
    outer.push(scope.raw_disposer())
    outer.push(fn() { order.push("inner") })
  })
  dispose()
  assert_eq(order, ["inner", "scope", "outer"])
}

///|
test "a dispatch reaches the key's listeners and its ancestors', while untagged listeners stay global (index.ts:158-185; scope.spec.ts:92-110)" {
  let ctx : @cordis.Context[ScopeService] = @cordis.Context::new()
  let key_a = @scope.ScopeKey::new()
  let key_b = @scope.ScopeKey::new()
  let scope_a = unwrap_scope(@scope.create_scope(ctx, key_a))
  let scope_b = unwrap_scope(@scope.create_scope(ctx, key_b))
  let heard : Array[String] = []
  let bus = scope_bus()
  let _ = bus.on(
    "scope-test/ping",
    fn(value, _next) {
      heard.push("global:" + value)
      None
    },
    ctx,
  )
  let _ = bus.on(
    "scope-test/ping",
    fn(value, _next) {
      heard.push("A:" + value)
      None
    },
    scope_a.ctx(),
  )
  let _ = bus.on(
    "scope-test/ping",
    fn(value, _next) {
      heard.push("B:" + value)
      None
    },
    scope_b.ctx(),
  )

  bus.emit(
    "scope-test/ping",
    "a",
    filter=@scope.scope_target(None, Some(key_a)).filter(),
  )
  bus.emit(
    "scope-test/ping",
    "b",
    filter=@scope.scope_target(None, Some(key_b)).filter(),
  )
  bus.emit(
    "scope-test/ping",
    "none",
    filter=@scope.scope_target(None, None).filter(),
  )

  assert_eq(heard, ["global:a", "A:a", "global:b", "B:b", "global:none"])
  scope_a.dispose()
  scope_b.dispose()
}

///|
test "a carrier consults the base filter it was built with before its own routing (index.ts:170-175; scope.spec.ts:112-131)" {
  let ctx : @cordis.Context[ScopeService] = @cordis.Context::new()
  let key = @scope.ScopeKey::new()
  let scope = unwrap_scope(@scope.create_scope(ctx, key))
  let heard : Array[String] = []
  let bus = scope_bus()
  let _ = bus.on(
    "scope-test/ping",
    fn(value, _next) {
      heard.push("global:" + value)
      None
    },
    ctx,
  )
  let _ = bus.on(
    "scope-test/ping",
    fn(value, _next) {
      heard.push("A:" + value)
      None
    },
    scope.ctx(),
  )
  let consulted : Ref[Int] = { val: 0, }
  let base = fn(_owner : @cordis.Context[ScopeService]) {
    consulted.val = consulted.val + 1
    false
  }

  bus.emit(
    "scope-test/ping",
    "vetoed",
    filter=@scope.scope_target(Some(base), Some(key)).filter(),
  )

  // A base filter that vetoes keeps its verdict, and is asked about every
  // candidate listener the way the receiver's filter was in TS.
  assert_eq(heard, [])
  assert_eq(consulted.val, 2)
  scope.dispose()
}

///|
test "a global listener bypasses carrier routing (index.ts:172-176; scope.spec.ts:133-142)" {
  let ctx : @cordis.Context[ScopeService] = @cordis.Context::new()
  let key = @scope.ScopeKey::new()
  let scope = unwrap_scope(@scope.create_scope(ctx, key))
  let heard : Array[String] = []
  let bus = scope_bus()
  let _ = bus.on(
    "scope-test/ping",
    fn(value, _next) {
      heard.push(value)
      None
    },
    scope.ctx(),
    global=true,
  )

  bus.emit(
    "scope-test/ping",
    "foreign",
    filter=@scope.scope_target(None, Some(@scope.ScopeKey::new())).filter(),
  )
  bus.emit(
    "scope-test/ping",
    "none",
    filter=@scope.scope_target(None, None).filter(),
  )

  assert_eq(heard, ["foreign", "none"])
  scope.dispose()
}

///|
test "a carrier tracks its key separately and exposes no subject (index.ts:187-204; scope.spec.ts:144-154)" {
  let key = @scope.ScopeKey::new()
  let carrier : @scope.ScopeCarrier[ScopeService] = @scope.scope_target(
    None,
    Some(key),
  )
  assert_eq(carrier.key(), Some(key))
  // An unkeyed carrier is still a carrier; it simply admits untagged listeners
  // only, which is what tells it apart from a dispatch that carries nothing.
  let unkeyed : @scope.ScopeCarrier[ScopeService] = @scope.scope_target(
    None,
    None,
  )
  assert_eq(unkeyed.key(), None)
  // The three receiver shapes the invariant distinguishes are exactly these.
  let absent : @scope.ScopeCarrier[ScopeService]? = None
  assert_false(@scope.DispatchReceiver::of(absent).is_carrier())
  assert_true(@scope.DispatchReceiver::of(Some(unkeyed)).is_carrier())
  assert_eq(@scope.DispatchReceiver::of(Some(unkeyed)).key(), None)
  assert_eq(@scope.DispatchReceiver::of(Some(carrier)).key(), Some(key))
}

///|
test "the parent chain links at mint, walks to its root, and rejects a cycle (index.ts:53-102; scope.spec.ts:157-171)" {
  let ctx : @cordis.Context[ScopeService] = @cordis.Context::new()
  let preset = @scope.ScopeKey::new()
  let agent = @scope.ScopeKey::new()
  let _ = unwrap_scope(@scope.create_scope(ctx, preset))
  let _ = unwrap_scope(@scope.create_scope(ctx, agent, parent=preset))

  assert_eq(@scope.scope_parent_of(agent), Some(preset))
  assert_eq(@scope.scope_parent_of(preset), None)
  assert_eq(@scope.scope_chain_of(Some(agent)), [agent, preset])
  assert_eq(@scope.scope_chain_of(None), [])
  assert_eq(
    expect_scope_error(@scope.bind_scope_parent(preset, agent)),
    @scope.Cycle,
  )
  assert_eq(
    expect_scope_error(@scope.bind_scope_parent(preset, preset)),
    @scope.Cycle,
  )
}

///|
test "a scope binds its parent at mint, and inherits the bind's rejections (index.ts:137-138; scope.spec.ts:157-193)" {
  let ctx : @cordis.Context[ScopeService] = @cordis.Context::new()
  let preset = @scope.ScopeKey::new()
  let agent = @scope.ScopeKey::new()
  let _ = unwrap_scope(@scope.create_scope(ctx, preset))
  let _ = unwrap_scope(@scope.create_scope(ctx, agent, parent=preset))

  // A second scope for a key that already has a parent is rejected the way a
  // bare bind is.
  assert_eq(
    expect_scope_error(@scope.create_scope(ctx, agent, parent=preset)),
    @scope.AlreadyBound,
  )
  // And so is a parent link that would close a cycle through the mint.
  assert_eq(
    expect_scope_error(@scope.create_scope(ctx, preset, parent=agent)),
    @scope.Cycle,
  )
}

///|
test "a scope cannot be minted under a context whose fiber is disposed (index.ts:139; fiber.ts:351-354)" {
  let ctx : @cordis.Context[ScopeService] = @cordis.Context::new()
  let scope = unwrap_scope(@scope.create_scope(ctx, @scope.ScopeKey::new()))
  scope.dispose()

  // The mint mounts a backing fiber, and a disposed owner refuses to mount one.
  assert_eq(
    expect_scope_error(@scope.create_scope(scope.ctx(), @scope.ScopeKey::new())),
    @scope.Mount(@cordis.InactiveEffect),
  )
}

///|
test "only the binding returned by the original bind may re-link a key (index.ts:61-82; scope.spec.ts:173-193)" {
  let ctx : @cordis.Context[ScopeService] = @cordis.Context::new()
  let preset_a = @scope.ScopeKey::new()
  let preset_b = @scope.ScopeKey::new()
  let agent = @scope.ScopeKey::new()
  let _ = unwrap_scope(@scope.create_scope(ctx, preset_a))
  let _ = unwrap_scope(@scope.create_scope(ctx, preset_b))
  let binding = match @scope.bind_scope_parent(agent, preset_a) {
    Ok(binding) => binding
    Err(_) => abort("expected the bind to succeed")
  }
  let _ = unwrap_scope(@scope.create_scope(ctx, agent))

  // A bound key cannot be re-bound from the outside; only the binding moves it.
  assert_eq(
    expect_scope_error(@scope.bind_scope_parent(agent, preset_b)),
    @scope.AlreadyBound,
  )
  assert_eq(binding.rebind(preset_b), Ok(()))
  assert_eq(@scope.scope_chain_of(Some(agent)), [agent, preset_b])

  // The rebind keeps the cycle check: a parent may not adopt its ancestor.
  let child = @scope.ScopeKey::new()
  let _ = match @scope.bind_scope_parent(child, agent) {
    Ok(child_binding) => child_binding
    Err(_) => abort("expected the child bind to succeed")
  }
  assert_eq(expect_scope_error(binding.rebind(child)), @scope.Cycle)
}

///|
test "an ancestor-tagged listener hears a descendant dispatch, never the reverse (index.ts:163-168; scope.spec.ts:195-221)" {
  let ctx : @cordis.Context[ScopeService] = @cordis.Context::new()
  let preset = @scope.ScopeKey::new()
  let agent = @scope.ScopeKey::new()
  let other = @scope.ScopeKey::new()
  let preset_scope = unwrap_scope(@scope.create_scope(ctx, preset))
  let agent_scope = unwrap_scope(@scope.create_scope(ctx, agent, parent=preset))
  let other_scope = unwrap_scope(@scope.create_scope(ctx, other))
  let heard : Array[String] = []
  let bus = scope_bus()
  let _ = bus.on(
    "probe/event",
    fn(_value, _next) {
      heard.push("untagged")
      None
    },
    ctx,
  )
  let _ = bus.on(
    "probe/event",
    fn(_value, _next) {
      heard.push("preset")
      None
    },
    preset_scope.ctx(),
  )
  let _ = bus.on(
    "probe/event",
    fn(_value, _next) {
      heard.push("agent")
      None
    },
    agent_scope.ctx(),
  )
  let _ = bus.on(
    "probe/event",
    fn(_value, _next) {
      heard.push("other")
      None
    },
    other_scope.ctx(),
  )

  // Dispatch at the AGENT key: its own tag and its ancestor's admit, a sibling
  // root does not.
  bus.emit(
    "probe/event",
    "agent",
    filter=@scope.scope_target(None, Some(agent)).filter(),
  )
  assert_eq(heard, ["untagged", "preset", "agent"])

  // Dispatch at the PRESET key: the agent-tagged listener sits BELOW the
  // dispatch key and stays excluded — events flow up the chain, not down.
  heard.clear()
  bus.emit(
    "probe/event",
    "preset",
    filter=@scope.scope_target(None, Some(preset)).filter(),
  )
  assert_eq(heard, ["untagged", "preset"])

  preset_scope.dispose()
  agent_scope.dispose()
  other_scope.dispose()
}
