// Blackbox tests for the initiator scope.
//
// Every case mirrors one in
// `deepseek-harness/packages/core/agent/tests/agent-initiator.spec.ts`, named
// with the line it comes from.
//
// # Cases the synchronous port cannot carry, and why
//
// TS carries the initiating agent in an `AsyncLocalStorage`, so a boundary stays
// live across `await` and several boundaries can be open at once on separate
// asynchronous chains. This port's scope is a stack that closes when the
// boundary call returns (see `agent/registry.mbt`), so the spec's
// continuation-shaped cases have no subject here:
//
//   :45  the Promise-identity half — `withInitiator(…, () => promise)` handed
//        back the exact Promise, and the initiator stayed visible after an
//        `await`. The synchronous half (exact returned value, the boundary
//        closed on return) is `:45` below.
//   :66  a branded Promise whose `then` throws — no Promise is returned.
//   :90  a settled Promise whose `@@species` blocks observer construction.
//   :104 two boundaries interleaved across `await` — replaced by the nested
//        precedence case below, which is the observable part.
//   :146 the rejected-operation half — a synchronous throw is `:146` below.
//   :188 a cross-realm (`node:vm`) Promise.
//   :213 a boundary returning the service's own disposal, and
//   :223 nested boundaries returning an ancestor's disposal — both exist to
//        keep the drain from waiting on its own boundary. With no drain there
//        is no wait; the case below keeps what remains observable: the scope is
//        disposed afterwards, and every retained reference is invalidated.
//   :239 an asynchronous teardown excluded from its own drain.

///|
test "reports an absent initiator and requires an active boundary (agent-initiator.spec.ts:38)" {
  let (ctx, registry) = mount()
  assert_true(registry.current_initiator() is None)
  assert_eq(
    scope_rejection(fn() raise { let _ = registry.require_initiator() }),
    "no initiating agent is active",
  )
  ctx.dispose()
}

///|
test "preserves the exact synchronous value across a boundary (agent-initiator.spec.ts:45)" {
  let (ctx, registry) = mount()
  let initiator = stub_agent(ctx, "identity")
  let value = registry.with_initiator(initiator, fn() raise {
    assert_true(registry.require_initiator().identity() == initiator.identity())
    7
  })
  assert_eq(value, 7)
  // The boundary closed when the call returned — the synchronous statement of
  // "the initiator is invisible once the operation settles".
  assert_true(registry.current_initiator() is None)
  ctx.dispose()
}

///|
test "an inner boundary shadows the outer one and both restore on return (agent-initiator.spec.ts:104)" {
  let (ctx, registry) = mount()
  let outer = stub_agent(ctx, "a")
  let inner = stub_agent(ctx, "b")
  registry.with_initiator(outer, fn() raise {
    assert_true(registry.require_initiator().identity() == outer.identity())
    registry.with_initiator(inner, fn() raise {
      assert_true(registry.require_initiator().identity() == inner.identity())
    })
    assert_true(registry.require_initiator().identity() == outer.identity())
  })
  assert_true(registry.current_initiator() is None)
  ctx.dispose()
}

///|
test "restores nested and explicitly cleared boundaries (agent-initiator.spec.ts:127)" {
  let (ctx, registry) = mount()
  let parent = stub_agent(ctx, "parent")
  let child = stub_agent(ctx, "child")
  registry.with_initiator(parent, fn() raise {
    assert_true(registry.require_initiator().identity() == parent.identity())
    registry.with_initiator(child, fn() raise {
      assert_true(registry.require_initiator().identity() == child.identity())
    })
    assert_true(registry.require_initiator().identity() == parent.identity())
    registry.without_initiator(fn() raise {
      assert_true(registry.current_initiator() is None)
      assert_eq(
        scope_rejection(fn() raise { let _ = registry.require_initiator() }),
        "no initiating agent is active",
      )
    })
    assert_true(registry.require_initiator().identity() == parent.identity())
  })
  assert_true(registry.current_initiator() is None)
  ctx.dispose()
}

///|
test "restores the parent after a synchronous throw (agent-initiator.spec.ts:146)" {
  let (ctx, registry) = mount()
  let parent = stub_agent(ctx, "parent")
  let child = stub_agent(ctx, "child")
  registry.with_initiator(parent, fn() raise {
    let thrown = try {
      registry.with_initiator(child, fn() raise {
        // A cleared boundary has no initiator, so the required read fails and
        // unwinds through both open boundaries.
        registry.without_initiator(fn() raise {
          let _ = registry.require_initiator()
        })
      })
      false
    } catch {
      _ => true
    }
    assert_true(thrown)
    assert_true(registry.require_initiator().identity() == parent.identity())
  })
  assert_true(registry.current_initiator() is None)
  ctx.dispose()
}

///|
test "stops new boundaries and invalidates retained references (agent-initiator.spec.ts:165)" {
  let (ctx, registry) = mount()
  let initiator = stub_agent(ctx, "draining")
  ctx.dispose()
  assert_eq(
    scope_rejection(fn() raise {
      let _ = registry.with_initiator(initiator, fn() { () })
    }),
    "agent initiator scope is disposed",
  )
  assert_eq(
    scope_rejection(fn() raise {
      let _ = registry.without_initiator(fn() { () })
    }),
    "agent initiator scope is disposed",
  )
  assert_eq(
    scope_rejection(fn() raise { let _ = registry.current_initiator() }),
    "agent initiator scope is disposed",
  )
  assert_eq(
    scope_rejection(fn() raise { let _ = registry.require_initiator() }),
    "agent initiator scope is disposed",
  )
  // The service itself left the context with its owner.
  assert_true(ctx.get(@agent.agent_service) is None)
}

///|
test "a boundary that disposes the service leaves the scope disposed (agent-initiator.spec.ts:213)" {
  let (ctx, registry) = mount()
  let initiator = stub_agent(ctx, "service-disposer")
  registry.with_initiator(initiator, fn() { ctx.dispose() })
  assert_eq(
    scope_rejection(fn() raise { let _ = registry.current_initiator() }),
    "agent initiator scope is disposed",
  )
}

///|
test "a nested boundary that disposes an ancestor leaves the scope disposed (agent-initiator.spec.ts:223)" {
  let (ctx, registry) = mount()
  let parent = stub_agent(ctx, "parent-disposer")
  let child = stub_agent(ctx, "child-disposer")
  // The nested boundary disposes the service while it is still open. The call
  // must return rather than unwind, and the scope must end up disposed — which
  // the two assertions below are what actually check.
  let _ = registry.with_initiator(parent, fn() raise {
    registry.with_initiator(child, fn() { ctx.dispose() })
  })
  assert_eq(
    scope_rejection(fn() raise { let _ = registry.current_initiator() }),
    "agent initiator scope is disposed",
  )
}
