// Blackbox tests for the scoped-registry store: the two insertion-ordered
// tables, the cursor contract they share, and the layer ownership `ScopedLayers`
// derives from a registration context.
//
// Each case names its source in
// `deepseek-harness/packages/core/scope/src/store.ts` and mirrors the matching
// case of `.../tests/store.spec.ts`, which is the behavior list this file ports.

///|
/// One registry layer as a host builds it: a named table plus an anonymous one,
/// both of which must be empty for the layer to count as empty. The spec's
/// `TestLayer` is the same shape.
struct TestLayer {
  named : @scope.NamedEntries[Int]
  anonymous : @scope.AnonymousEntries[String]
}

///|
impl @scope.ScopeLayer for TestLayer with fn is_empty(self) {
  self.named.is_empty() && self.anonymous.is_empty()
}

///|
/// Build a layer whose duplicate diagnostic names the scope it belongs to, the
/// way a host layer does.
fn test_layer(scope : @scope.ScopeKey?) -> Result[TestLayer, String] {
  let owner = match scope {
    None => "global"
    Some(_) => "scoped"
  }
  Ok({
    named: @scope.NamedEntries::new(fn(name) { owner + " duplicate: " + name }),
    anonymous: @scope.AnonymousEntries::new(),
  })
}

///|
/// Unwrap a layer set the test expects to build.
fn unwrap_layers(
  result : Result[@scope.ScopedLayers[TestLayer], String],
) -> @scope.ScopedLayers[TestLayer] {
  match result {
    Ok(layers) => layers
    Err(_) => abort("expected the layer set to build")
  }
}

///|
/// Report the message a layer set the test expects to fail produced.
fn expect_layers_failure(
  result : Result[@scope.ScopedLayers[TestLayer], String],
) -> String {
  match result {
    Err(message) => message
    Ok(_) => abort("expected the layer set to fail")
  }
}

///|
/// Unwrap a registration the test expects to succeed.
fn unwrap_registration(
  result : Result[@cordis.Disposable, String],
) -> @cordis.Disposable {
  match result {
    Ok(dispose) => dispose
    Err(_) => abort("expected the registration to succeed")
  }
}

///|
/// Report the message a registration the test expects to fail produced.
fn expect_failure(result : Result[@cordis.Disposable, String]) -> String {
  match result {
    Err(message) => message
    Ok(_) => abort("expected the registration to fail")
  }
}

///|
/// A notification callback that records each change.
fn recording_notifications(
  events : Array[String],
) -> () -> Result[Unit, String] {
  fn() {
    events.push("notify")
    Ok(())
  }
}

///|
test "named entries own duplicate diagnostics, lookup, order, live iteration and exact undo (store.ts:23-105; store.spec.ts:34-61)" {
  let entries : @scope.NamedEntries[Int] = @scope.NamedEntries::new(fn(name) {
    "caller duplicate: " + name
  })
  let undo_a = unwrap_registration(entries.insert("a", 1))
  let values = entries.values()
  assert_eq(values.next(), Some(1))
  let undo_b = unwrap_registration(entries.insert("b", 2))

  // The cursor was opened before `b` existed and still sees it.
  assert_eq(values.to_array(), [2])
  assert_eq(entries.keys().to_array(), ["a", "b"])
  assert_eq(entries.entries().to_array(), [("a", 1), ("b", 2)])
  assert_eq(entries.get("a"), Some(1))
  assert_eq(entries.get("missing"), None)
  assert_true(entries.has("b"))
  assert_false(entries.has("missing"))
  assert_false(entries.is_empty())
  assert_eq(expect_failure(entries.insert("a", 3)), "caller duplicate: a")

  // The undo removes only its own entry, and asking twice changes nothing.
  undo_a()
  let _ = unwrap_registration(entries.insert("a", 3))
  undo_a()
  assert_eq(entries.get("a"), Some(3))
  undo_b()
  assert_eq(entries.entries().to_array(), [("a", 3)])
}

///|
test "a drained named table detaches the cursors of the generation it replaced (store.ts:44-54; store.spec.ts:63-74)" {
  let entries : @scope.NamedEntries[Int] = @scope.NamedEntries::new(fn(name) {
    "duplicate: " + name
  })
  let undo = unwrap_registration(entries.insert("first", 1))
  let values = entries.values()
  assert_eq(values.next(), Some(1))

  undo()
  let _ = unwrap_registration(entries.insert("replacement", 2))
  assert_eq(values.next(), None)
  assert_eq(entries.values().to_array(), [2])
}

///|
test "anonymous entries own equal values independently and undo exactly (store.ts:107-150; store.spec.ts:77-93)" {
  let entries : @scope.AnonymousEntries[Int] = @scope.AnonymousEntries::new()
  let undo_first = entries.append(7)
  let values = entries.values()
  assert_eq(values.next(), Some(7))
  let undo_second = entries.append(7)

  // The second append is a second registration of the same value.
  assert_eq(values.to_array(), [7])
  assert_eq(entries.values().to_array(), [7, 7])
  undo_first()
  undo_first()
  assert_eq(entries.values().to_array(), [7])
  undo_second()
  assert_true(entries.is_empty())
}

///|
test "a drained anonymous table detaches the cursors of the generation it replaced (store.ts:117-133; store.spec.ts:95-106)" {
  let entries : @scope.AnonymousEntries[Int] = @scope.AnonymousEntries::new()
  let undo = entries.append(1)
  let values = entries.values()
  assert_eq(values.next(), Some(1))

  undo()
  let _ = entries.append(2)
  assert_eq(values.next(), None)
  assert_eq(entries.values().to_array(), [2])
}

///|
test "layers build the global layer eagerly, and reads never create a scoped one (store.ts:159-217; store.spec.ts:109-128)" {
  let created : Array[@scope.ScopeKey?] = []
  let layers = unwrap_layers(
    @scope.ScopedLayers::new(
      fn(scope) {
        created.push(scope)
        test_layer(scope)
      },
      fn() { Ok(()) },
    ),
  )
  let key = @scope.ScopeKey::new()
  let _ = unwrap_registration(layers.global().named.insert("a", 1))
  let _ = unwrap_registration(layers.global().named.insert("shared", 2))

  assert_eq(created, [None])
  assert_true(layers.peek(None) is None)
  assert_true(layers.peek(Some(key)) is None)
  assert_eq(layers.merge(Some(key), fn(layer) { layer.named }).to_array(), [
    ("a", 1),
    ("shared", 2),
  ])
  assert_eq(created, [None])
}

///|
test "one context gives a scoped registration both its visibility and its ownership, and the layer outlives it (store.ts:226-266; store.spec.ts:130-172)" {
  let ctx : @cordis.Context[ScopeService] = @cordis.Context::new()
  let key = @scope.ScopeKey::new()
  let scope = unwrap_scope(@scope.create_scope(ctx, key))
  let changed : Ref[Int] = { val: 0, }
  let created : Array[@scope.ScopeKey?] = []
  let layers = unwrap_layers(
    @scope.ScopedLayers::new(
      fn(selected) {
        created.push(selected)
        test_layer(selected)
      },
      fn() {
        changed.val = changed.val + 1
        Ok(())
      },
    ),
  )
  let _ = unwrap_registration(layers.global().named.insert("a", 1))
  let _ = unwrap_registration(layers.global().named.insert("shared", 1))
  let remove_named = unwrap_registration(
    layers.effect(
      scope.ctx(),
      fn(layer) { layer.named.insert("shared", 2) },
      notify=false,
    ),
  )
  let remove_tail = unwrap_registration(
    layers.effect(
      scope.ctx(),
      fn(layer) { layer.named.insert("c", 3) },
      notify=false,
    ),
  )
  let remove_anonymous = unwrap_registration(
    layers.effect(
      scope.ctx(),
      fn(layer) { Ok(layer.anonymous.append("kept")) },
      notify=false,
    ),
  )

  // The scoped layer was created on first registration, never by a read.
  assert_eq(created, [None, Some(key)])
  assert_eq(layers.merge(Some(key), fn(layer) { layer.named }).to_array(), [
    ("a", 1),
    ("shared", 2),
    ("c", 3),
  ])
  assert_eq(changed.val, 0)

  remove_named()
  assert_true(layers.peek(Some(key)) is Some(_))
  assert_eq(layers.merge(Some(key), fn(layer) { layer.named }).to_array(), [
    ("a", 1),
    ("shared", 1),
    ("c", 3),
  ])
  // The anonymous table still holds the layer, so it is not reclaimed yet.
  remove_tail()
  assert_true(layers.peek(Some(key)) is Some(_))
  remove_anonymous()
  assert_true(layers.peek(Some(key)) is None)
  scope.dispose()
}

///|
test "merge layers the scope chain farthest ancestor first, so the nearest scope wins a name (store.ts:185-217; store.spec.ts:130-172)" {
  let ctx : @cordis.Context[ScopeService] = @cordis.Context::new()
  let preset_key = @scope.ScopeKey::new()
  let agent_key = @scope.ScopeKey::new()
  let preset_scope = unwrap_scope(@scope.create_scope(ctx, preset_key))
  let agent_scope = unwrap_scope(
    @scope.create_scope(ctx, agent_key, parent=preset_key),
  )
  let layers = unwrap_layers(
    @scope.ScopedLayers::new(fn(scope) { test_layer(scope) }, fn() { Ok(()) }),
  )
  let _ = unwrap_registration(
    layers.effect(
      preset_scope.ctx(),
      fn(layer) { layer.named.insert("shared", 10) },
      notify=false,
    ),
  )
  let _ = unwrap_registration(
    layers.effect(
      agent_scope.ctx(),
      fn(layer) { layer.named.insert("shared", 20) },
      notify=false,
    ),
  )
  let _ = unwrap_registration(
    layers.effect(
      agent_scope.ctx(),
      fn(layer) { layer.named.insert("agent-only", 30) },
      notify=false,
    ),
  )

  // The chain reads farthest ancestor first, which is the order a caller layers
  // them in to give the nearest scope the final word.
  assert_eq(
    layers
    .chain_layers(Some(agent_key))
    .map(fn(layer) { layer.named.get("shared") }),
    [Some(10), Some(20)],
  )
  assert_eq(
    layers.merge(Some(agent_key), fn(layer) { layer.named }).to_array(),
    [("shared", 20), ("agent-only", 30)],
  )
  // The ancestor keeps its own view: nothing a descendant registers reaches it.
  assert_eq(
    layers.merge(Some(preset_key), fn(layer) { layer.named }).to_array(),
    [("shared", 10)],
  )
  preset_scope.dispose()
  agent_scope.dispose()
}

///|
test "a registration runs its action, notifies, undoes and notifies again, once (store.ts:219-266; store.spec.ts:174-200)" {
  let ctx : @cordis.Context[ScopeService] = @cordis.Context::new()
  let events : Array[String] = []
  let layers = unwrap_layers(
    @scope.ScopedLayers::new(
      fn(scope) { test_layer(scope) },
      recording_notifications(events),
    ),
  )
  let dispose = unwrap_registration(
    layers.effect(ctx, fn(layer) {
      events.push("action")
      let undo = unwrap_registration(layer.named.insert("x", 1))
      Ok(fn() {
        events.push("undo")
        undo()
      })
    }),
  )

  assert_eq(events, ["action", "notify"])
  dispose()
  dispose()
  assert_eq(events, ["action", "notify", "undo", "notify"])
  assert_true(@scope.ScopeLayer::is_empty(layers.global()))
}

///|
test "the undo is registered through the context's own effect, so winding the context down runs it (store.ts:230, 264-265; store.spec.ts:202-214)" {
  let ctx : @cordis.Context[ScopeService] = @cordis.Context::new()
  let events : Array[String] = []
  let layers = unwrap_layers(
    @scope.ScopedLayers::new(
      fn(scope) { test_layer(scope) },
      recording_notifications(events),
    ),
  )
  let _ = unwrap_registration(
    layers.effect(ctx, fn(layer) {
      let undo = unwrap_registration(layer.named.insert("kept", 1))
      Ok(fn() {
        events.push("undo")
        undo()
      })
    }),
  )

  // The disposer the registration returns is the context effect's own, and the
  // context owns the same registration, so disposing it unwinds the entry even
  // though that disposer was never called.
  ctx.dispose()
  assert_eq(events, ["notify", "undo", "notify"])
  assert_true(@scope.ScopeLayer::is_empty(layers.global()))
}

///|
test "a failed factory or action reclaims what it created, and never an existing layer (store.ts:248-256; store.spec.ts:216-257)" {
  let ctx : @cordis.Context[ScopeService] = @cordis.Context::new()
  let key = @scope.ScopeKey::new()
  let scope = unwrap_scope(@scope.create_scope(ctx, key))
  let fail_factory : Ref[Bool] = { val: true, }
  let layers = unwrap_layers(
    @scope.ScopedLayers::new(
      fn(selected) {
        match selected {
          Some(_) => if fail_factory.val { return Err("factory failed") }
          None => ()
        }
        test_layer(selected)
      },
      fn() { Ok(()) },
    ),
  )

  // A factory that never produced a layer leaves nothing behind.
  assert_eq(
    expect_failure(
      layers.effect(
        scope.ctx(),
        fn(layer) { layer.named.insert("never", 1) },
        notify=false,
      ),
    ),
    "factory failed",
  )
  assert_true(layers.peek(Some(key)) is None)

  // An action that fails reclaims the layer this registration just created.
  fail_factory.val = false
  assert_eq(
    expect_failure(
      layers.effect(
        scope.ctx(),
        fn(_layer) { Err("action failed") },
        notify=false,
      ),
    ),
    "action failed",
  )
  assert_true(layers.peek(Some(key)) is None)

  // A layer that already held something is not this registration's to discard.
  let dispose = unwrap_registration(
    layers.effect(
      scope.ctx(),
      fn(layer) { layer.named.insert("kept", 1) },
      notify=false,
    ),
  )
  assert_eq(
    expect_failure(
      layers.effect(
        scope.ctx(),
        fn(_layer) { Err("second action failed") },
        notify=false,
      ),
    ),
    "second action failed",
  )
  assert_eq(layers.peek(Some(key)).unwrap().named.get("kept"), Some(1))
  dispose()

  // A layer another registration already opened is not this one's to discard
  // either, even while it is still empty — only the registration that created it
  // reclaims it, on its own disposal.
  let empty_key = @scope.ScopeKey::new()
  let empty_scope = unwrap_scope(@scope.create_scope(ctx, empty_key))
  let holding = unwrap_registration(
    layers.effect(empty_scope.ctx(), fn(_layer) { Ok(fn() {  }) }, notify=false),
  )
  assert_true(layers.peek(Some(empty_key)) is Some(_))
  assert_eq(
    expect_failure(
      layers.effect(
        empty_scope.ctx(),
        fn(_layer) { Err("third action failed") },
        notify=false,
      ),
    ),
    "third action failed",
  )
  assert_true(layers.peek(Some(empty_key)) is Some(_))
  holding()
  assert_true(layers.peek(Some(empty_key)) is None)
  empty_scope.dispose()
  scope.dispose()
}

///|
test "a global factory that fails reports the failure rather than a half-built registry (store.ts:165-170)" {
  let failed = expect_layers_failure(
    @scope.ScopedLayers::new(fn(_scope) { Err("global factory failed") }, fn() {
      Ok(())
    }),
  )
  assert_eq(failed, "global factory failed")
}

///|
test "a failing action on a global registration has no layer to reclaim, and still reports (store.ts:248-256; store.spec.ts:216-257)" {
  let ctx : @cordis.Context[ScopeService] = @cordis.Context::new()
  let layers = unwrap_layers(
    @scope.ScopedLayers::new(fn(scope) { test_layer(scope) }, fn() { Ok(()) }),
  )

  // The eager global layer is never created by a registration, so there is
  // nothing this failure could reclaim.
  assert_eq(
    expect_failure(
      layers.effect(
        ctx,
        fn(_layer) { Err("global action failed") },
        notify=false,
      ),
    ),
    "global action failed",
  )
  assert_true(@scope.ScopeLayer::is_empty(layers.global()))
}

///|
test "a notification that fails rolls the registration back through its own undo (store.ts:257-263; store.spec.ts:259-288)" {
  let ctx : @cordis.Context[ScopeService] = @cordis.Context::new()
  let key = @scope.ScopeKey::new()
  let scope = unwrap_scope(@scope.create_scope(ctx, key))
  let events : Array[String] = []
  let notifications : Ref[Int] = { val: 0, }
  let layers = unwrap_layers(
    @scope.ScopedLayers::new(fn(selected) { test_layer(selected) }, fn() {
      events.push("notify")
      notifications.val = notifications.val + 1
      if notifications.val == 1 {
        Err("change failed")
      } else {
        Ok(())
      }
    }),
  )

  let failed = expect_failure(
    layers.effect(scope.ctx(), fn(layer) {
      let undo = unwrap_registration(layer.named.insert("rollback", 1))
      Ok(fn() {
        events.push("undo")
        undo()
      })
    }),
  )

  assert_eq(failed, "change failed")
  assert_eq(events, ["notify", "undo", "notify"])
  assert_true(layers.peek(Some(key)) is None)
  scope.dispose()
}
