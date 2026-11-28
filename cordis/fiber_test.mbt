// Blackbox tests for the cordis fiber: mounting a plugin, the state machine it
// moves through, the disposal stack, and the dependency wait.
//
// Each case names its source: a chapter of `deepseek-harness/docs/cordis-tutorial/`
// (the mount/unmount walkthroughs the stage plan aligns to) or the TS original
// in `deepseek-harness/vendor/cordis/src/{fiber,registry,reflect}.ts`.

///|
/// Mount a plugin and fail the test when the mount itself is rejected.
fn[V] mount(
  ctx : @cordis.Context[V],
  plugin : @cordis.Plugin[V],
) -> @cordis.Fiber[V] {
  match ctx.registry().plugin(ctx, plugin) {
    Ok(fiber) => fiber
    Err(_) => abort("expected the mount to succeed")
  }
}

///|
/// Mount a plugin with an explicit config.
fn[V] mount_with(
  ctx : @cordis.Context[V],
  plugin : @cordis.Plugin[V],
  config : @cordis.Config,
) -> @cordis.Fiber[V] {
  match ctx.registry().plugin(ctx, plugin, config~) {
    Ok(fiber) => fiber
    Err(_) => abort("expected the mount to succeed")
  }
}

///|
/// The service the fiber tests register: one enum covering the heterogeneous
/// services a context holds, as in `context_test.mbt`.
enum FiberService {
  Timer(Int)
} derive(Eq, Debug)

///|
test "a plugin mounts, runs its callback, and reaches ACTIVE (01-first-plugin.md:16-18, fiber.ts:299-319)" {
  let ctx : @cordis.Context[FiberService] = @cordis.Context::new()
  let ran : Array[String] = []
  let plugin = @cordis.Plugin::new("hello", fn(_ctx, _config) {
    ran.push("apply")
  })
  let fiber = mount(ctx, plugin)
  assert_eq(ran, ["apply"])
  assert_eq(fiber.state(), @cordis.FiberState::Active)
  assert_true(fiber.uid() is Some(_))
  // The display name labels the fiber in diagnostics (01-first-plugin.md:21).
  assert_eq(fiber.name(), "hello")
  // The registry tracks the mounted fiber (06-composition-and-hmr.md:73-80).
  assert_eq(ctx.registry().size(), 1)
  assert_eq(ctx.registry().fibers().length(), 1)
}

///|
test "the state machine runs PENDING → LOADING → ACTIVE → UNLOADING → DISPOSED (02-lifecycle-and-effects.md:68-80, fiber.ts:147-154)" {
  let ctx : @cordis.Context[FiberService] = @cordis.Context::new()
  let seen : Array[@cordis.FiberEvent] = []
  ctx.registry().on_event(fn(_fiber, event) { seen.push(event) })
  let fiber = mount(ctx, @cordis.Plugin::new("machine", fn(_ctx, _config) {  }))
  assert_eq(fiber.state(), @cordis.FiberState::Active)
  fiber.dispose()
  assert_eq(fiber.state(), @cordis.FiberState::Disposed)
  assert_eq(seen, [
    @cordis.FiberEvent::Mounted,
    @cordis.FiberEvent::StatusChanged(@cordis.FiberState::Loading),
    @cordis.FiberEvent::StatusChanged(@cordis.FiberState::Active),
    @cordis.FiberEvent::Disposed,
    @cordis.FiberEvent::StatusChanged(@cordis.FiberState::Unloading),
    @cordis.FiberEvent::StatusChanged(@cordis.FiberState::Disposed),
  ])
}

///|
test "a plugin that raises fails its fiber and reports the error (01-first-plugin.md:81-89, fiber.ts:659-664)" {
  let ctx : @cordis.Context[FiberService] = @cordis.Context::new()
  let plugin = @cordis.Plugin::new("exploding", fn(_ctx, _config) raise {
    raise StartupBoom
  })
  let fiber = mount(ctx, plugin)
  // The process does not die here as it does in the tutorial: the failure is
  // recorded on the fiber and reported by `await_result`.
  assert_eq(fiber.state(), @cordis.FiberState::Failed)
  assert_true(fiber.error() is Some(_))
  match fiber.await_result() {
    Ok(_) => abort("expected the startup error to be reported")
    Err(error) =>
      match error {
        @cordis.FiberError::Startup(message) =>
          assert_true(message.contains("StartupBoom"))
        _ => abort("expected a Startup error")
      }
  }
}

///|
/// The error a failing plugin body raises.
suberror StartupBoom

///|
test "effects run during load and their disposers run during unload (02-lifecycle-and-effects.md:20-27, fiber.ts:427-460)" {
  let ctx : @cordis.Context[FiberService] = @cordis.Context::new()
  let log : Array[String] = []
  let plugin = @cordis.Plugin::new("heartbeat", fn(ctx, _config) {
    log.push("loading")
    let _ = ctx.effect(fn(scope) {
      log.push("acquire")
      scope.push(fn() { log.push("release") })
    })
  })
  let fiber = mount(ctx, plugin)
  assert_eq(log, ["loading", "acquire"])
  // `fiber.dispose()` runs the cleanup and settles before returning
  // (02-lifecycle-and-effects.md:66).
  fiber.dispose()
  assert_eq(log, ["loading", "acquire", "release"])
}

///|
test "a fiber unwinds its effects in reverse registration order (02-lifecycle-and-effects.md:94, fiber.ts:444-446)" {
  let ctx : @cordis.Context[FiberService] = @cordis.Context::new()
  let order : Array[String] = []
  let plugin = @cordis.Plugin::new("ordered", fn(ctx, _config) {
    let names = ["a", "b", "c"]
    for name in names {
      let _ = ctx.effect(fn(scope) {
        order.push("register " + name)
        scope.push(fn() { order.push("dispose " + name) })
      })
    }
  })
  let fiber = mount(ctx, plugin)
  assert_eq(order, ["register a", "register b", "register c"])
  fiber.dispose()
  // The invariant the stage plan asks for: newest registration releases first.
  assert_eq(order, [
    "register a", "register b", "register c", "dispose c", "dispose b", "dispose a",
  ])
}

///|
test "a child plugin is disposed with its parent, between its siblings (02-lifecycle-and-effects.md:66, :90, fiber.ts:265-297)" {
  let ctx : @cordis.Context[FiberService] = @cordis.Context::new()
  let order : Array[String] = []
  let child = @cordis.Plugin::new("child", fn(ctx, _config) {
    let _ = ctx.effect(fn(scope) {
      scope.push(fn() { order.push("child released") })
    })
  })
  let parent = @cordis.Plugin::new("parent", fn(ctx, _config) {
    let _ = ctx.effect(fn(scope) {
      scope.push(fn() { order.push("parent first effect") })
    })
    let _ = mount(ctx, child)
    let _ = ctx.effect(fn(scope) {
      scope.push(fn() { order.push("parent second effect") })
    })
  })
  let fiber = mount(ctx, parent)
  assert_eq(ctx.registry().fibers().length(), 2)
  fiber.dispose()
  // The child's teardown is itself a registration on the parent, so it unwinds
  // in place: after the effect registered behind it, before the one before it.
  assert_eq(order, [
    "parent second effect", "child released", "parent first effect",
  ])
  assert_eq(ctx.registry().fibers().length(), 0)
}

///|
test "a plugin whose inject is unprovided stays PENDING and never runs (06-composition-and-hmr.md:63, :105-107, fiber.ts:611-623)" {
  let ctx : @cordis.Context[FiberService] = @cordis.Context::new()
  let ran : Array[String] = []
  let plugin = @cordis.Plugin::new(
    "needs-timer",
    fn(_ctx, _config) { ran.push("needs-timer loaded") },
    inject=@cordis.Inject::Names(["timer"]),
  )
  let fiber = mount(ctx, plugin)
  assert_eq(fiber.state(), @cordis.FiberState::Pending)
  assert_eq(ran, [])
  // A PENDING fiber is a legitimate state, not an error (06-composition-and-hmr.md:63).
  assert_true(fiber.await_result() is Ok(_))
}

///|
test "providing the missing service activates the waiting fiber (06-composition-and-hmr.md:109, reflect.ts:307-336)" {
  let ctx : @cordis.Context[FiberService] = @cordis.Context::new()
  let ran : Array[String] = []
  let plugin = @cordis.Plugin::new(
    "needs-timer",
    fn(_ctx, _config) { ran.push("loaded") },
    inject=@cordis.Inject::Names(["timer"]),
  )
  let fiber = mount(ctx, plugin)
  assert_eq(fiber.state(), @cordis.FiberState::Pending)
  let _ = ctx.provide("timer", Timer(1))
  assert_eq(fiber.state(), @cordis.FiberState::Active)
  assert_eq(ran, ["loaded"])
}

///|
test "unloading the provider returns the dependent to PENDING (reflect.ts:299-300, fiber.ts:625-639)" {
  let ctx : @cordis.Context[FiberService] = @cordis.Context::new()
  let ran : Array[String] = []
  let released : Array[String] = []
  let provider = @cordis.Plugin::new("provider", fn(ctx, _config) {
    let _ = ctx.provide("timer", Timer(7))
  })
  let dependent = @cordis.Plugin::new(
    "dependent",
    fn(ctx, _config) {
      ran.push("loaded")
      let _ = ctx.effect(fn(scope) {
        scope.push(fn() { released.push("unloaded") })
      })
    },
    inject=@cordis.Inject::Names(["timer"]),
  )
  let waiting = mount(ctx, dependent)
  assert_eq(waiting.state(), @cordis.FiberState::Pending)
  let holder = mount(ctx, provider)
  assert_eq(waiting.state(), @cordis.FiberState::Active)
  // Withdrawing the service unloads the dependent: it drops back to PENDING and
  // its registrations unwind (fiber.ts:625-639).
  holder.dispose()
  assert_eq(waiting.state(), @cordis.FiberState::Pending)
  assert_eq(released, ["unloaded"])
  assert_eq(ran, ["loaded"])
}

///|
test "a service is invisible to dependents while its provider is loading (reflect.ts:241, fiber.ts:597-609)" {
  let ctx : @cordis.Context[FiberService] = @cordis.Context::new()
  let during : Array[FiberService?] = []
  let after : Array[FiberService?] = []
  let plugin = @cordis.Plugin::new("provider", fn(ctx, _config) {
    let _ = ctx.provide("timer", Timer(3))
    // The fiber is LOADING here, so its own registration is not yet visible to
    // a strict read — only an explicit non-strict one sees it.
    during.push(ctx.get("timer"))
    during.push(ctx.get("timer", strict=false))
  })
  let fiber = mount(ctx, plugin)
  after.push(ctx.get("timer"))
  assert_eq(during, [None, Some(Timer(3))])
  assert_eq(after, [Some(Timer(3))])
  assert_eq(fiber.state(), @cordis.FiberState::Active)
}

///|
test "a config that fails validation fails the fiber before the plugin runs (fiber.ts:50-62, :641-644)" {
  let ctx : @cordis.Context[FiberService] = @cordis.Context::new()
  let ran : Array[String] = []
  let plugin = @cordis.Plugin::new(
    "validated",
    fn(_ctx, _config) { ran.push("apply") },
    validate=fn(_config) { Err(["model is required"]) },
  )
  let fiber = mount(ctx, plugin)
  assert_eq(ran, [])
  assert_eq(fiber.state(), @cordis.FiberState::Failed)
  assert_eq(
    fiber.await_result(),
    Err(@cordis.FiberError::ConfigIssues(["model is required"])),
  )
}

///|
test "update rejects an invalid config and leaves the running plugin alone (fiber.ts:736-753)" {
  let ctx : @cordis.Context[FiberService] = @cordis.Context::new()
  let accepted : Array[String] = []
  let plugin = @cordis.Plugin::new(
    "validated",
    fn(_ctx, config) {
      match config.get("model") {
        Some(model) => accepted.push(model)
        None => accepted.push("unset")
      }
    },
    validate=fn(config) {
      match config.get("model") {
        Some(_) => Ok(config)
        None => Err(["model is required"])
      }
    },
  )
  let fiber = mount_with(ctx, plugin, @cordis.Config::of([("model", "m0")]))
  assert_eq(accepted, ["m0"])
  let rejected = fiber.update(@cordis.Config::of([("other", "x")]))
  assert_eq(
    rejected,
    Err(@cordis.FiberError::ConfigIssues(["model is required"])),
  )
  // The rejected config never reached the plugin, which is still ACTIVE with the
  // config it was loaded with.
  assert_eq(fiber.state(), @cordis.FiberState::Active)
  assert_eq(accepted, ["m0"])
  assert_eq(fiber.config().get("model"), Some("m0"))
  // rc.12 resolves the candidate before replacing anything: the rejected input
  // never becomes the retained raw config either.
  assert_eq(fiber.raw_config().get("model"), Some("m0"))
}

///|
test "update validates the new config and restarts the plugin (fiber.ts:736-753, f2f563c681)" {
  let ctx : @cordis.Context[FiberService] = @cordis.Context::new()
  let accepted : Array[String] = []
  let plugin = @cordis.Plugin::new(
    "configurable",
    fn(_ctx, config) {
      match config.get("model") {
        Some(model) => accepted.push(model)
        None => accepted.push("unset")
      }
    },
    validate=fn(config) { Ok(config) },
  )
  let fiber = mount(ctx, plugin)
  assert_eq(accepted, ["unset"])
  let updated = fiber.update(@cordis.Config::of([("model", "m1")]))
  assert_eq(updated, Ok(()))
  // The reload re-ran the callback with the validated config.
  assert_eq(accepted, ["unset", "m1"])
  assert_eq(fiber.state(), @cordis.FiberState::Active)
  assert_eq(fiber.config().get("model"), Some("m1"))
  // `update` publishes both the raw and the effective config of the one
  // canonical fiber; the port has no registry wrapper to delegate through.
  assert_eq(fiber.raw_config().get("model"), Some("m1"))
  assert_eq(fiber.config().get("model"), Some("m1"))
}

///|
test "resolve_config validates a candidate without publishing it (fiber.ts:653-668, e199aa1bc7)" {
  let ctx : @cordis.Context[FiberService] = @cordis.Context::new()
  let ran : Array[String] = []
  let plugin = @cordis.Plugin::new(
    "configurable",
    fn(_ctx, config) {
      match config.get("model") {
        Some(model) => ran.push(model)
        None => ran.push("unset")
      }
    },
    validate=fn(config) {
      match config.get("model") {
        Some(_) => Ok(config)
        None => Err(["model is required"])
      }
    },
  )
  let initial = @cordis.Config::of([("model", "m0")])
  let fiber = mount_with(ctx, plugin, initial)
  assert_eq(fiber.raw_config(), initial)
  assert_eq(fiber.config(), initial)
  // A valid candidate resolves but is not published, and the plugin is not
  // re-run: raw and effective config stay the running values.
  let candidate = @cordis.Config::of([("model", "m1")])
  assert_eq(fiber.resolve_config(candidate), Ok(candidate))
  assert_eq(fiber.raw_config(), initial)
  assert_eq(fiber.config(), initial)
  assert_eq(ran, ["m0"])
  // An invalid candidate reports the schema issues and changes nothing.
  assert_eq(
    fiber.resolve_config(@cordis.Config::of([("other", "x")])),
    Err(@cordis.FiberError::ConfigIssues(["model is required"])),
  )
  assert_eq(fiber.state(), @cordis.FiberState::Active)
  assert_eq(fiber.raw_config(), initial)
  assert_eq(fiber.config(), initial)
  assert_eq(ran, ["m0"])
}

///|
test "setting raw config retains input without publishing or reloading (fiber.ts:642-651)" {
  let ctx : @cordis.Context[FiberService] = @cordis.Context::new()
  let ran : Array[String] = []
  let plugin = @cordis.Plugin::new(
    "configurable",
    fn(_ctx, config) {
      match config.get("model") {
        Some(model) => ran.push(model)
        None => ran.push("unset")
      }
    },
    validate=fn(config) { Ok(config) },
  )
  let initial = @cordis.Config::of([("model", "m0")])
  let fiber = mount_with(ctx, plugin, initial)
  let pending = @cordis.Config::of([("model", "m1")])
  fiber.set_raw_config(pending)
  // The raw input is retained, but the running plugin and its effective
  // config are untouched until the next activation.
  assert_eq(fiber.raw_config(), pending)
  assert_eq(fiber.config(), initial)
  assert_eq(ran, ["m0"])
  assert_eq(fiber.state(), @cordis.FiberState::Active)
  // Restarting resolves the retained raw input.
  assert_eq(fiber.restart(), Ok(()))
  assert_eq(fiber.config(), pending)
  assert_eq(ran, ["m0", "m1"])
}

///|
test "restart unloads and reloads the plugin (fiber.ts:718-723)" {
  let ctx : @cordis.Context[FiberService] = @cordis.Context::new()
  let log : Array[String] = []
  let plugin = @cordis.Plugin::new("restartable", fn(ctx, _config) {
    log.push("load")
    let _ = ctx.effect(fn(scope) { scope.push(fn() { log.push("unload") }) })
  })
  let fiber = mount(ctx, plugin)
  assert_eq(log, ["load"])
  assert_eq(fiber.restart(), Ok(()))
  // The old registrations unwound before the new ones were made.
  assert_eq(log, ["load", "unload", "load"])
  assert_eq(fiber.state(), @cordis.FiberState::Active)
}

///|
test "disposing a PENDING fiber still unwinds what it already owns (fiber.ts:277-286)" {
  let ctx : @cordis.Context[FiberService] = @cordis.Context::new()
  let released : Array[String] = []
  // A fiber that never activated can already own registrations: an
  // `internal/plugin` observer runs before dependencies are resolved, and the
  // tutorial's `fiber.dispose()` path must still unwind them.
  ctx
  .registry()
  .on_event(fn(fiber, event) {
    match event {
      @cordis.FiberEvent::Mounted => {
        let _ = fiber.effect(fn(scope) {
          scope.push(fn() { released.push("released") })
        })
      }
      _ => ()
    }
  })
  let fiber = mount(
    ctx,
    @cordis.Plugin::new(
      "waiting",
      fn(_ctx, _config) {  },
      inject=@cordis.Inject::Names(["timer"]),
    ),
  )
  // The epoch never left INACTIVE, so disposal has no epoch transition to drive
  // and must drain the stack on its own.
  assert_eq(fiber.state(), @cordis.FiberState::Pending)
  fiber.dispose()
  assert_eq(released, ["released"])
  assert_eq(fiber.state(), @cordis.FiberState::Disposed)
}

///|
test "a disposed fiber refuses new work and disposes only once (fiber.ts:265-297, :351-354, :415-422)" {
  let ctx : @cordis.Context[FiberService] = @cordis.Context::new()
  let released : Array[String] = []
  let plugin = @cordis.Plugin::new("once", fn(ctx, _config) {
    let _ = ctx.effect(fn(scope) {
      scope.push(fn() { released.push("released") })
    })
  })
  let fiber = mount(ctx, plugin)
  fiber.dispose()
  fiber.dispose()
  assert_eq(released, ["released"])
  assert_eq(fiber.uid(), None)
  assert_true(
    fiber.effect(fn(_scope) {  }) is Err(@cordis.FiberError::InactiveEffect),
  )
  assert_eq(fiber.restart(), Err(@cordis.FiberError::InactiveEffect))
  assert_eq(
    fiber.update(@cordis.Config::empty()),
    Err(@cordis.FiberError::InactiveEffect),
  )
}

///|
test "the registry drops a plugin's runtime with its last fiber (registry.ts:258-267, fiber.ts:270-275)" {
  let ctx : @cordis.Context[FiberService] = @cordis.Context::new()
  let plugin = @cordis.Plugin::new("shared", fn(_ctx, _config) {  })
  let first = mount(ctx, plugin)
  let second = mount(ctx, plugin)
  // Both fibers share one runtime: the record is the plugin's identity.
  assert_eq(ctx.registry().size(), 1)
  assert_eq(ctx.registry().fibers().length(), 2)
  first.dispose()
  assert_eq(ctx.registry().size(), 1)
  assert_eq(ctx.registry().fibers().length(), 1)
  second.dispose()
  assert_eq(ctx.registry().size(), 0)
  assert_eq(ctx.registry().fibers().length(), 0)
}

///|
test "delete disposes every fiber of a plugin (registry.ts:258-267)" {
  let ctx : @cordis.Context[FiberService] = @cordis.Context::new()
  let released : Array[String] = []
  let plugin = @cordis.Plugin::new("shared", fn(ctx, _config) {
    let _ = ctx.effect(fn(scope) {
      scope.push(fn() { released.push("released") })
    })
  })
  let first = mount(ctx, plugin)
  let second = mount(ctx, plugin)
  assert_true(ctx.registry().delete(plugin))
  assert_eq(released, ["released", "released"])
  assert_eq(first.state(), @cordis.FiberState::Disposed)
  assert_eq(second.state(), @cordis.FiberState::Disposed)
  assert_eq(ctx.registry().size(), 0)
  // Deleting a plugin that was never registered reports nothing to remove.
  assert_false(ctx.registry().delete(plugin))
}

///|
test "a fiber is named after the nearest named ancestor (fiber.ts:336-343)" {
  let ctx : @cordis.Context[FiberService] = @cordis.Context::new()
  let child_name : Array[String] = []
  let child = @cordis.Plugin::new("", fn(ctx, _config) {
    // An unnamed plugin inherits its parent's label for diagnostics.
    child_name.push(
      match ctx.registry().fibers().last() {
        Some(fiber) => fiber.name()
        None => "none"
      },
    )
  })
  let parent = @cordis.Plugin::new("parent", fn(ctx, _config) {
    let _ = mount(ctx, child)
  })
  let fiber = mount(ctx, parent)
  assert_eq(fiber.name(), "parent")
  assert_eq(child_name, ["parent"])
}

///|
test "the root context owns no fiber, so an unnamed plugin is named root (fiber.ts:336-343)" {
  let ctx : @cordis.Context[FiberService] = @cordis.Context::new()
  let fiber = mount(ctx, @cordis.Plugin::new("", fn(_ctx, _config) {  }))
  assert_eq(fiber.name(), "root")
  // A context that owns no fiber is ACTIVE from the start, like the root fiber
  // of `fiber.ts:320-332`.
  assert_eq(ctx.state(), @cordis.FiberState::Active)
}

///|
test "inject config reaches the fiber's context as an intercept entry (fiber.ts:238-245)" {
  let ctx : @cordis.Context[FiberService] = @cordis.Context::new()
  let seen : Array[String?] = []
  let intercept = @cordis.Config::of([("model", "fast")])
  let plugin = @cordis.Plugin::new(
    "consumer",
    fn(ctx, _config) { seen.push(ctx.resolve_config("llm").get("model")) },
    inject=@cordis.Inject::Configs([("llm", Some(intercept))]),
  )
  // The declaration is not satisfied, so the plugin waits — but its context
  // already carries the intercept config the declaration asked for.
  let fiber = mount(ctx, plugin)
  assert_eq(fiber.state(), @cordis.FiberState::Pending)
  assert_eq(fiber.ctx().resolve_config("llm").get("model"), Some("fast"))
  // The parent context is untouched.
  assert_eq(ctx.resolve_config("llm").get("model"), None)
  assert_eq(seen, [])
}

///|
test "inject waits on availability, not just registration (fiber.ts:597-609, service.ts:14-15)" {
  let ctx : @cordis.Context[FiberService] = @cordis.Context::new()
  let ran : Array[String] = []
  let mut ready = false
  let provider = @cordis.Plugin::new("gated", fn(ctx, _config) {
    let _ = ctx.provide("timer", Timer(1), check=fn() { ready })
  })
  let consumer = @cordis.Plugin::new(
    "consumer",
    fn(_ctx, _config) { ran.push("loaded") },
    inject=@cordis.Inject::Names(["timer"]),
  )
  let waiting = mount(ctx, consumer)
  let holder = mount(ctx, provider)
  // The service is registered but its predicate rejects it, so the consumer
  // still waits: availability, not registration, is what a dependency needs.
  assert_eq(holder.state(), @cordis.FiberState::Active)
  assert_eq(waiting.state(), @cordis.FiberState::Pending)
  assert_eq(ran, [])
  // A predicate that starts passing is noticed by the next notification, and
  // mounting the provider again is one.
  ready = true
  holder.dispose()
  assert_eq(waiting.state(), @cordis.FiberState::Pending)
  let _ = mount(ctx, provider)
  assert_eq(waiting.state(), @cordis.FiberState::Active)
  assert_eq(ran, ["loaded"])
}

///|
test "a fiber cannot be mounted in a disposed context (registry.ts:320)" {
  let ctx : @cordis.Context[FiberService] = @cordis.Context::new()
  let fiber = mount(ctx, @cordis.Plugin::new("outer", fn(_ctx, _config) {  }))
  fiber.dispose()
  // Mounting below the disposed fiber is refused; the root context it was
  // mounted from is still live.
  assert_true(
    fiber
    .ctx()
    .registry()
    .plugin(fiber.ctx(), @cordis.Plugin::new("late", fn(_ctx, _config) {  }))
    is Err(@cordis.FiberError::InactiveEffect),
  )
  assert_eq(ctx.state(), @cordis.FiberState::Active)
}

///|
test "registry observers report service changes by name (reflect.ts:330-334)" {
  let ctx : @cordis.Context[FiberService] = @cordis.Context::new()
  let changed : Array[String] = []
  ctx.registry().on_service(fn(name) { changed.push(name) })
  let _ = ctx.provide("timer", Timer(1))
  assert_eq(changed, ["timer"])
}

///|
test "registry.inject is shorthand for a plugin with a dependency declaration (registry.ts:300-302)" {
  let ctx : @cordis.Context[FiberService] = @cordis.Context::new()
  let ran : Array[String] = []
  let mounted = ctx
    .registry()
    .inject(
      ctx,
      @cordis.Inject::Names(["timer"]),
      fn(_ctx, _config) { ran.push("loaded") },
      name="needs-timer",
    )
  let fiber = match mounted {
    Ok(fiber) => fiber
    Err(_) => abort("expected the mount to succeed")
  }
  assert_eq(fiber.inject().names(), ["timer"])
  assert_eq(fiber.name(), "needs-timer")
  assert_eq(fiber.state(), @cordis.FiberState::Pending)
  assert_eq(ran, [])
  let _ = ctx.provide("timer", Timer(1))
  assert_eq(fiber.state(), @cordis.FiberState::Active)
  assert_eq(ran, ["loaded"])
}

///|
test "a notification stays inside the isolation scope the name resolves to (reflect.ts:314, :332)" {
  let ctx : @cordis.Context[FiberService] = @cordis.Context::new()
  let ran : Array[String] = []
  let scoped = ctx.isolate("timer", label="scope-a")
  let plugin = @cordis.Plugin::new(
    "consumer",
    fn(_ctx, _config) { ran.push("loaded") },
    inject=@cordis.Inject::Names(["timer"]),
  )
  let fiber = mount(scoped, plugin)
  assert_eq(fiber.state(), @cordis.FiberState::Pending)
  // A provider in the root scope resolves the name to a different label, so it
  // does not wake this dependent.
  let _ = ctx.provide("timer", Timer(1))
  assert_eq(fiber.state(), @cordis.FiberState::Pending)
  // The provider that shares the label does.
  let _ = scoped.provide("timer", Timer(2))
  assert_eq(fiber.state(), @cordis.FiberState::Active)
  assert_eq(ran, ["loaded"])
}

///|
test "an effect cannot be registered while the fiber is unloading (fiber.ts:420-422)" {
  let ctx : @cordis.Context[FiberService] = @cordis.Context::new()
  let refused : Array[Bool] = []
  let consumer_fiber : Array[@cordis.Fiber[FiberService]] = []
  let provider = @cordis.Plugin::new("provider", fn(ctx, _config) {
    let _ = ctx.provide("timer", Timer(1))
  })
  let consumer = @cordis.Plugin::new(
    "consumer",
    fn(ctx, _config) {
      let _ = ctx.effect(fn(scope) {
        scope.push(fn() {
          // Losing a dependency unloads the fiber with its uid still set, so the
          // state gate is what refuses this registration, not the uid gate.
          match consumer_fiber.get(0) {
            Some(fiber) =>
              refused.push(
                fiber.effect(fn(_scope) {  })
                is Err(@cordis.FiberError::InactiveEffect),
              )
            None => ()
          }
        })
      })
    },
    inject=@cordis.Inject::Names(["timer"]),
  )
  let waiting = mount(ctx, consumer)
  consumer_fiber.push(waiting)
  let holder = mount(ctx, provider)
  assert_eq(waiting.state(), @cordis.FiberState::Active)
  holder.dispose()
  assert_eq(refused, [true])
}

///|
test "update on a waiting fiber re-resolves dependencies instead of restarting (fiber.ts:739-746)" {
  let ctx : @cordis.Context[FiberService] = @cordis.Context::new()
  let seen : Array[String] = []
  let plugin = @cordis.Plugin::new(
    "waiting",
    fn(_ctx, config) {
      match config.get("model") {
        Some(model) => seen.push(model)
        None => seen.push("unset")
      }
    },
    inject=@cordis.Inject::Names(["timer"]),
  )
  let fiber = mount(ctx, plugin)
  assert_eq(fiber.state(), @cordis.FiberState::Pending)
  assert_eq(fiber.update(@cordis.Config::of([("model", "m1")])), Ok(()))
  // Nothing loaded and nothing failed: the new config is retained as raw input
  // for whichever activation comes next, while the effective config is not yet
  // resolved (fiber.ts:762-773).
  assert_eq(fiber.state(), @cordis.FiberState::Pending)
  assert_eq(fiber.raw_config().get("model"), Some("m1"))
  assert_true(fiber.config().get("model") is None)
  assert_eq(seen, [])
  let _ = ctx.provide("timer", Timer(1))
  assert_eq(fiber.state(), @cordis.FiberState::Active)
  assert_eq(fiber.config().get("model"), Some("m1"))
  assert_eq(seen, ["m1"])
}

///|
test "missing counts a registered service whose provider is not active yet (fiber.ts:597-609)" {
  let ctx : @cordis.Context[FiberService] = @cordis.Context::new()
  let missing : Array[Array[String]] = []
  let plugin = @cordis.Plugin::new("provider", fn(ctx, _config) {
    let _ = ctx.provide("timer", Timer(1))
    // The fiber is LOADING here, so the service it just registered does not
    // satisfy a dependency declaration yet.
    missing.push(ctx.missing(@cordis.Inject::Names(["timer"])))
    missing.push(ctx.missing(@cordis.Inject::Names(["other"])))
  })
  let _ = mount(ctx, plugin)
  assert_eq(missing, [["timer"], ["other"]])
}

///|
test "a provision stays held during its provider's teardown, then the dependent reloads (fiber.ts:734-739)" {
  let root : @cordis.Context[FiberService] = @cordis.Context::new()
  let loaded : Array[String] = []
  let provided : Array[Bool] = []
  let replacement = @cordis.Plugin::new("replacement", fn(ctx, _config) {
    provided.push(ctx.provide("timer", Timer(2)) is Ok(_))
  })
  let consumer = @cordis.Plugin::new(
    "consumer",
    fn(ctx, _config) {
      loaded.push("load")
      let _ = ctx.effect(fn(scope) {
        scope.push(fn() {
          // rc.12 notifies the dependent as the provider leaves ACTIVE, but
          // keeps the provision until the dependent has finished its own
          // teardown. A replacement started from that teardown therefore cannot
          // take the label yet.
          let _ = mount(root, replacement)
        })
      })
    },
    inject=@cordis.Inject::Names(["timer"]),
  )
  let provider = @cordis.Plugin::new("provider", fn(ctx, _config) {
    let _ = ctx.provide("timer", Timer(1))
  })
  let consumer_fiber = mount(root, consumer)
  let holder = mount(root, provider)
  assert_eq(consumer_fiber.state(), @cordis.FiberState::Active)
  holder.dispose()
  assert_eq(provided, [false])
  assert_eq(consumer_fiber.state(), @cordis.FiberState::Pending)
  assert_eq(loaded, ["load"])
  // Once the provider has finished, the label is free and the same replacement
  // activates the dependent again.
  let _ = mount(root, replacement)
  assert_eq(provided, [false, true])
  assert_eq(consumer_fiber.state(), @cordis.FiberState::Active)
  assert_eq(loaded, ["load", "load"])
}

///|
test "a failed fiber retries only through update, not through a dependency change (fiber.ts:655-656)" {
  let ctx : @cordis.Context[FiberService] = @cordis.Context::new()
  let attempts : Array[String] = []
  let mut fail = true
  let consumer = @cordis.Plugin::new(
    "failing",
    fn(_ctx, _config) raise {
      attempts.push("attempt")
      if fail {
        raise StartupBoom
      }
    },
    inject=@cordis.Inject::Names(["timer"]),
  )
  let fiber = mount(ctx, consumer)
  assert_eq(fiber.state(), @cordis.FiberState::Pending)
  let first = mount(
    ctx,
    @cordis.Plugin::new("provider", fn(ctx, _config) {
      let _ = ctx.provide("timer", Timer(1))
    }),
  )
  assert_eq(fiber.state(), @cordis.FiberState::Failed)
  assert_eq(attempts, ["attempt"])
  // The replacement satisfies the declaration again, but a failed fiber does
  // not retry on a dependency change.
  first.dispose()
  let _second = mount(
    ctx,
    @cordis.Plugin::new("provider", fn(ctx, _config) {
      let _ = ctx.provide("timer", Timer(2))
    }),
  )
  assert_eq(fiber.state(), @cordis.FiberState::Failed)
  assert_eq(attempts, ["attempt"])
  // Only `update` clears the recorded failure and lets the callback run again.
  fail = false
  assert_eq(fiber.update(@cordis.Config::empty()), Ok(()))
  assert_eq(fiber.state(), @cordis.FiberState::Active)
  assert_eq(attempts, ["attempt", "attempt"])
}

///|
test "a provider notifies its dependents before disposing its own effects (fiber.ts:609-623, :734-739)" {
  let ctx : @cordis.Context[FiberService] = @cordis.Context::new()
  let order : Array[String] = []
  let consumer = @cordis.Plugin::new(
    "consumer",
    fn(ctx, _config) {
      let _ = ctx.effect(fn(scope) {
        scope.push(fn() { order.push("consumer-unload") })
      })
    },
    inject=@cordis.Inject::Names(["timer"]),
  )
  let waiting = mount(ctx, consumer)
  let holder = mount(
    ctx,
    @cordis.Plugin::new("provider", fn(ctx, _config) {
      let _ = ctx.provide("timer", Timer(1))
      let _ = ctx.effect(fn(scope) {
        scope.push(fn() { order.push("provider-unload") })
      })
    }),
  )
  assert_eq(waiting.state(), @cordis.FiberState::Active)
  holder.dispose()
  // Leaving ACTIVE wakes the dependent first, so its teardown runs before the
  // provider's own registrations unwind.
  assert_eq(order, ["consumer-unload", "provider-unload"])
  assert_eq(waiting.state(), @cordis.FiberState::Pending)
}
