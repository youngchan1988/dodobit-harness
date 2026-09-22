// Blackbox tests for the cordis event kernel.
//
// Each case names its source: the TS original in
// `deepseek-harness/vendor/cordis/src/events.ts`, or the dispatch-mode
// contract in `deepseek-harness/docs/cordis-primer.md:15-35`. The primer's
// mode table is authoritative for ordering and return-value behavior, the TS
// source for the `isBailed` predicate and the option semantics.

///|
/// Render a dispatch mode for the observer trace.
fn mode_name(mode : @cordis.DispatchMode) -> String {
  match mode {
    @cordis.Emit => "emit"
    @cordis.Parallel => "parallel"
    @cordis.Serial => "serial"
    @cordis.Bail => "bail"
    @cordis.Waterfall => "waterfall"
  }
}

///|
test "emit runs listeners in registration order and discards results (primer:21)" {
  let bus : @cordis.EventBus[String, String] = @cordis.EventBus::new()
  let seen : Array[String] = []
  let _ = bus.on(
    "evt",
    (payload, _next) => {
      seen.push("first:" + payload)
      None
    },
    "a",
  )
  let _ = bus.on(
    "evt",
    (payload, _next) => {
      seen.push("second:" + payload)
      Some(@cordis.Str("ignored"))
    },
    "a",
  )
  bus.emit("evt", "x")
  assert_eq(seen, ["first:x", "second:x"])
}

///|
test "prepend runs before ordinary registrations, newest first (events.ts:255-256, primer:33)" {
  let bus : @cordis.EventBus[String, String] = @cordis.EventBus::new()
  let seen : Array[String] = []
  let _ = bus.on(
    "evt",
    (_payload, _next) => {
      seen.push("ordinary")
      None
    },
    "a",
  )
  let _ = bus.on(
    "evt",
    (_payload, _next) => {
      seen.push("prepended-1")
      None
    },
    "a",
    prepend=true,
  )
  let _ = bus.on(
    "evt",
    (_payload, _next) => {
      seen.push("prepended-2")
      None
    },
    "a",
    prepend=true,
  )
  bus.emit("evt", "x")
  assert_eq(seen, ["prepended-2", "prepended-1", "ordinary"])
}

///|
test "the non-waterfall modes hand listeners a next that returns nothing (events.ts:194-196)" {
  let bus : @cordis.EventBus[String, String] = @cordis.EventBus::new()
  let observed : Array[@cordis.EventValue?] = []
  let _ = bus.on(
    "evt",
    (_payload, next) => {
      observed.push(next())
      None
    },
    "a",
  )
  bus.emit("evt", "x")
  let expected : Array[@cordis.EventValue?] = [None]
  assert_eq(observed, expected)
}

///|
test "is_bailed treats null, false and undefined as not bailed (events.ts:13-15)" {
  assert_false(@cordis.is_bailed(None))
  assert_false(@cordis.is_bailed(Some(@cordis.Null)))
  assert_false(@cordis.is_bailed(Some(@cordis.Bool(false))))
  assert_true(@cordis.is_bailed(Some(@cordis.Bool(true))))
  // JavaScript `!== null && !== false && !== undefined` is not truthiness:
  // the falsy `0` and `""` both stop a bail dispatch.
  assert_true(@cordis.is_bailed(Some(@cordis.Int(0))))
  assert_true(@cordis.is_bailed(Some(@cordis.Str(""))))
}

///|
test "bail skips non-bailing results and stops at the first bail value (primer:25)" {
  let bus : @cordis.EventBus[String, String] = @cordis.EventBus::new()
  let seen : Array[String] = []
  let _ = bus.on(
    "evt",
    (_payload, _next) => {
      seen.push("null")
      Some(@cordis.Null)
    },
    "a",
  )
  let _ = bus.on(
    "evt",
    (_payload, _next) => {
      seen.push("false")
      Some(@cordis.Bool(false))
    },
    "a",
  )
  let _ = bus.on(
    "evt",
    (_payload, _next) => {
      seen.push("zero")
      Some(@cordis.Int(0))
    },
    "a",
  )
  let _ = bus.on(
    "evt",
    (_payload, _next) => {
      seen.push("never")
      None
    },
    "a",
  )
  assert_eq(bus.bail("evt", "x"), Some(@cordis.Int(0)))
  assert_eq(seen, ["null", "false", "zero"])
}

///|
test "bail returns no value when no listener bails (primer:25)" {
  let bus : @cordis.EventBus[String, String] = @cordis.EventBus::new()
  let seen : Array[String] = []
  let _ = bus.on(
    "evt",
    (_payload, _next) => {
      seen.push("a")
      Some(@cordis.Null)
    },
    "a",
  )
  let _ = bus.on(
    "evt",
    (_payload, _next) => {
      seen.push("b")
      None
    },
    "a",
  )
  let result : @cordis.EventValue? = bus.bail("evt", "x")
  assert_eq(result, None)
  assert_eq(seen, ["a", "b"])
}

///|
test "serial runs listeners in order and stops at the first bail (primer:24)" {
  let bus : @cordis.EventBus[String, String] = @cordis.EventBus::new()
  let seen : Array[String] = []
  let _ = bus.on(
    "evt",
    (_payload, _next) => {
      seen.push("a")
      None
    },
    "a",
  )
  let _ = bus.on(
    "evt",
    (_payload, _next) => {
      seen.push("b")
      Some(@cordis.Str("stop"))
    },
    "a",
  )
  let _ = bus.on(
    "evt",
    (_payload, _next) => {
      seen.push("c")
      None
    },
    "a",
  )
  assert_eq(bus.serial("evt", "x"), Some(@cordis.Str("stop")))
  assert_eq(seen, ["a", "b"])
}

///|
test "parallel runs every listener and discards return values (primer:23)" {
  let bus : @cordis.EventBus[String, String] = @cordis.EventBus::new()
  let seen : Array[String] = []
  let _ = bus.on(
    "evt",
    (_payload, _next) => {
      seen.push("a")
      Some(@cordis.Str("would bail"))
    },
    "a",
  )
  let _ = bus.on(
    "evt",
    (_payload, _next) => {
      seen.push("b")
      None
    },
    "a",
  )
  bus.parallel("evt", "x")
  assert_eq(seen, ["a", "b"])
}

///|
test "waterfall delegates through next and propagates the value back (primer:31)" {
  let bus : @cordis.EventBus[Int, String] = @cordis.EventBus::new()
  let seen : Array[String] = []
  let _ = bus.on(
    "evt",
    (_payload, next) => {
      seen.push("outer")
      match next() {
        Some(@cordis.Int(value)) => Some(@cordis.Int(value * 10))
        other => other
      }
    },
    "a",
  )
  let _ = bus.on(
    "evt",
    (_payload, next) => {
      seen.push("inner")
      match next() {
        Some(@cordis.Int(value)) => Some(@cordis.Int(value + 1))
        other => other
      }
    },
    "a",
  )
  let result = bus.waterfall("evt", 1, () => Some(@cordis.Int(100)))
  assert_eq(result, Some(@cordis.Int(1010)))
  assert_eq(seen, ["outer", "inner"])
}

///|
test "waterfall calls the caller's next when no listener is registered (events.ts:238)" {
  let bus : @cordis.EventBus[Int, String] = @cordis.EventBus::new()
  let result = bus.waterfall("evt", 7, () => Some(@cordis.Int(7)))
  assert_eq(result, Some(@cordis.Int(7)))
}

///|
test "waterfall short-circuits when a listener returns without next (primer:35)" {
  let bus : @cordis.EventBus[Int, String] = @cordis.EventBus::new()
  let seen : Array[String] = []
  let _ = bus.on(
    "evt",
    (_payload, _next) => {
      seen.push("veto")
      Some(@cordis.Str("vetoed"))
    },
    "a",
  )
  let _ = bus.on(
    "evt",
    (_payload, next) => {
      seen.push("never")
      next()
    },
    "a",
  )
  let result = bus.waterfall("evt", 0, () => {
    seen.push("fallback")
    None
  })
  assert_eq(result, Some(@cordis.Str("vetoed")))
  assert_eq(seen, ["veto"])
}

///|
test "waterfall prepend runs before ordinary registrations (primer:33)" {
  let bus : @cordis.EventBus[Int, String] = @cordis.EventBus::new()
  let seen : Array[String] = []
  let _ = bus.on(
    "evt",
    (_payload, next) => {
      seen.push("ordinary")
      next()
    },
    "a",
  )
  let _ = bus.on(
    "evt",
    (_payload, next) => {
      seen.push("prepended")
      next()
    },
    "a",
    prepend=true,
  )
  let _ = bus.waterfall("evt", 0, () => {
    seen.push("fallback")
    None
  })
  assert_eq(seen, ["prepended", "ordinary", "fallback"])
}

///|
test "dispatch filtering hides other owners' listeners unless global (events.ts:171-174)" {
  let bus : @cordis.EventBus[String, String] = @cordis.EventBus::new()
  let seen : Array[String] = []
  let _ = bus.on(
    "evt",
    (_payload, _next) => {
      seen.push("mine")
      None
    },
    "me",
  )
  let _ = bus.on(
    "evt",
    (_payload, _next) => {
      seen.push("theirs")
      None
    },
    "them",
  )
  let _ = bus.on(
    "evt",
    (_payload, _next) => {
      seen.push("global")
      None
    },
    "them",
    global=true,
  )
  bus.emit("evt", "x", filter=owner => owner == "me")
  assert_eq(seen, ["mine", "global"])
  seen.clear()
  bus.emit("evt", "x")
  assert_eq(seen, ["mine", "theirs", "global"])
}

///|
test "the disposer removes a listener and reports whether it was registered (events.ts:269-275)" {
  let bus : @cordis.EventBus[String, String] = @cordis.EventBus::new()
  let seen : Array[String] = []
  let dispose = bus.on(
    "evt",
    (_payload, _next) => {
      seen.push("hit")
      None
    },
    "a",
  )
  bus.emit("evt", "x")
  assert_true(dispose())
  assert_false(dispose())
  bus.emit("evt", "x")
  assert_eq(seen, ["hit"])
}

///|
test "once disposes itself after the first dispatch (events.ts:312-318)" {
  let bus : @cordis.EventBus[String, String] = @cordis.EventBus::new()
  let seen : Array[String] = []
  let dispose = bus.once(
    "evt",
    (_payload, _next) => {
      seen.push("hit")
      None
    },
    "a",
  )
  bus.emit("evt", "x")
  bus.emit("evt", "x")
  assert_eq(seen, ["hit"])
  assert_false(dispose())
}

///|
test "dispatch observers see public events with their mode, but not internal ones (events.ts:168-170)" {
  let bus : @cordis.EventBus[String, String] = @cordis.EventBus::new()
  let seen : Array[String] = []
  bus.on_dispatch((mode, name) => seen.push(mode_name(mode) + ":" + name))
  bus.emit("evt", "x")
  let _ = bus.bail("evt", "x")
  let _ = bus.serial("evt", "x")
  bus.parallel("evt", "x")
  let _ = bus.waterfall("evt", "x", () => None)
  bus.emit("internal/update", "x")
  assert_eq(seen, [
    "emit:evt", "bail:evt", "serial:evt", "parallel:evt", "waterfall:evt",
  ])
}
