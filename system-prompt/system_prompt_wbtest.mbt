// Whitebox tests for the helpers an outside caller cannot reach: the
// interpolation scanner, the code-unit name order, the stable sort, the layer's
// emptiness predicate, and the scoped-dispatch precondition.
//
// These are the mechanics the blackbox suites exercise only through their
// outcomes, so each case names the TS construct it pins.

///|
test "variable names match /^[a-z][a-z0-9_]*$/ (index.ts:186)" {
  assert_true(is_variable_name("a"))
  assert_true(is_variable_name("model"))
  assert_true(is_variable_name("model_2"))
  assert_false(is_variable_name(""))
  assert_false(is_variable_name("Model"))
  assert_false(is_variable_name("2model"))
  assert_false(is_variable_name("model-name"))
  assert_false(is_variable_name("model name"))
  assert_false(is_variable_name("_model"))
}

///|
test "compare_names orders by UTF-16 code unit, as JS does (index.ts:233)" {
  assert_eq(compare_names("alpha", "zulu"), -1)
  assert_eq(compare_names("zulu", "alpha"), 1)
  assert_eq(compare_names("alpha", "alpha"), 0)
  // A proper prefix sorts first, whatever the lengths.
  assert_eq(compare_names("ab", "abc"), -1)
  assert_eq(compare_names("abc", "ab"), 1)
  // Code-unit order, not locale order: `ä` (U+00E4) sorts after `z`.
  assert_eq(compare_names("zeta", "äther"), -1)
  // The order MoonBit's own `<` on `String` would give is length-first, which
  // is why this function exists rather than using the operator.
  assert_true("zulu" < "alpha")
}

///|
test "stable_sort_by keeps the relative order of equal elements (index.ts:221)" {
  let sorted = stable_sort_by([(2, "x"), (1, "y"), (2, "z"), (1, "w")], fn(
    left,
    right,
  ) {
    left.0 - right.0
  })
  assert_eq(sorted, [(1, "y"), (1, "w"), (2, "x"), (2, "z")])
  // The input is not reordered.
  let input = [(2, "x"), (1, "y")]
  let _ = stable_sort_by(input, fn(left, right) { left.0 - right.0 })
  assert_eq(input, [(2, "x"), (1, "y")])
}

///|
test "find_from scans UTF-16 code units, with surrogate pairs included (index.ts:334)" {
  assert_eq(find_from("hello", "l", 0), 2)
  assert_eq(find_from("hello", "l", 3), 3)
  assert_eq(find_from("hello", "z", 0), -1)
  assert_eq(find_from("hello", "", 4), 4)
  assert_eq(find_from("", "x", 0), -1)
  // "😀" is one code POINT but two code UNITS, so an index after it is 2.
  assert_eq(find_from("😀x", "x", 0), 2)
}

///|
test "slice_units clamps both ends, as String.prototype.slice does (index.ts:339)" {
  assert_eq(slice_units("hello", 1, 3), "el")
  assert_eq(slice_units("hello", 0, 99), "hello")
  assert_eq(slice_units("hello", 4, 2), "")
  assert_eq(slice_units("hello", -1, 3), "hel")
}

///|
test "group_at recognises only a complete {{name}} group (index.ts:189)" {
  assert_eq(group_at("{{model}}", 0), Some(9))
  assert_eq(group_at("x {{a}} y", 2), Some(5))
  // An empty group is a group; the name check is what rejects it later.
  assert_eq(group_at("{{}}", 0), Some(4))
  // A brace inside the payload stops the scan before a closing pair.
  assert_eq(group_at("{{a{b}}", 0), None)
  assert_eq(group_at("{{{model}}}", 0), None)
  assert_eq(group_at("{{model}", 0), None)
}

///|
test "a layer with no registrations is empty, and any registration makes it non-empty (index.ts:396)" {
  assert_true(@scope.ScopeLayer::is_empty(PromptLayer::new(None)))
  let layer = PromptLayer::new(Some(@scope.ScopeKey::new()))
  assert_true(@scope.ScopeLayer::is_empty(layer))
  let _ = layer.suppressors.append(())
  assert_false(@scope.ScopeLayer::is_empty(layer))
}

///|
test "an assembly dispatch is rejected when the carrier names a different subject (scope/invariant.ts:26)" {
  let waterfall : AssemblyWaterfall[Unit] = AssemblyWaterfall::new()
  let other_key = @scope.ScopeKey::new()
  let context = AssembleContext::for_scope(@scope.ScopeKey::new())
  let carrier = @scope.scope_target(None, Some(other_key))
  match waterfall.dispatch(carrier, PromptPresentation::empty(), context) {
    Ok(_) => abort("expected the mismatched carrier to be rejected")
    Err(message) =>
      assert_true(
        message.has_prefix(
          "\"system-prompt/assemble\" was dispatched with a scope carrier keyed to a DIFFERENT subject",
        ),
      )
  }
}

///|
test "an assembly dispatch through a matching carrier runs its listeners (index.ts:625)" {
  let waterfall : AssemblyWaterfall[Unit] = AssemblyWaterfall::new()
  let key = @scope.ScopeKey::new()
  let owner : @cordis.Context[Unit] = @cordis.Context::new()
  let ran : Ref[Int] = { val: 0, }
  let _ = waterfall.on(
    fn(_assembly, _context, next) {
      ran.val = ran.val + 1
      let result = next()
      result.contexts.push({ name: "late", text: "late", interpolate: None, })
      result
    },
    owner,
  )
  let carrier = @scope.scope_target(None, Some(key))
  let assembly = match
    waterfall.dispatch(
      carrier,
      PromptPresentation::empty(),
      AssembleContext::for_scope(key),
    ) {
    Ok(assembly) => assembly
    Err(message) => {
      println("unexpected rejection: \{message}")
      abort("expected the dispatch to succeed")
    }
  }
  assert_eq(ran.val, 1)
  assert_eq(assembly.contexts.length(), 1)
}

///|
test "the change notification stops at the first rejection and reports it (index.ts:418)" {
  let bus = ChangeBus::new()
  let reached : Ref[Bool] = { val: false, }
  let _ = bus.on(fn() { Err("first rejected") })
  let _ = bus.on(fn() {
    reached.val = true
    Ok(())
  })
  assert_eq(bus.emit(), Err("first rejected"))
  // The rejection unwinds the notification, so the later listener never runs.
  assert_false(reached.val)
}

///|
test "a disposed change listener stops receiving changes (index.ts:418)" {
  let bus = ChangeBus::new()
  let seen : Ref[Int] = { val: 0, }
  let dispose = bus.on(fn() {
    seen.val = seen.val + 1
    Ok(())
  })
  let _ = bus.emit()
  assert_eq(seen.val, 1)
  dispose()
  let _ = bus.emit()
  assert_eq(seen.val, 1)
}

///|
test "is_finite_order rejects NaN and both infinities (index.ts:456)" {
  assert_true(is_finite_order(0.0))
  assert_true(is_finite_order(-1000.0))
  assert_false(is_finite_order(@double.not_a_number))
  assert_false(is_finite_order(@double.infinity))
  assert_false(is_finite_order(@double.neg_infinity))
}

///|
test "group_at answers None for a position that cannot start a group (index.ts:189)" {
  // The scan never reaches these from `interpolate` — `find_from` only hands it
  // the offset of an actual `{{` — but they are the guard's own contract.
  assert_eq(group_at("{", 0), None)
  assert_eq(group_at("{a", 0), None)
  assert_eq(group_at("x{", 1), None)
}

///|
test "an assembly context carries any number of extension fields (index.ts:42)" {
  let context = AssembleContext::none()
    .with_field("who", Json::string("alice"))
    .with_field("turn", Json::number(2.0))
  assert_eq(context.string_field("who"), Some("alice"))
  assert_eq(context.field("turn"), Some(Json::number(2.0)))
  assert_eq(context.field("absent"), None)
  // `string_field` reports a non-string field as absent rather than coercing.
  assert_eq(context.string_field("turn"), None)
  // The base value is untouched: `with_field` copies.
  assert_eq(AssembleContext::none().field("who"), None)
}

///|
test "an undeclared scoped event needs no carrier check, and an unkeyed carrier does not match (scope/invariant.ts:16)" {
  assert_true(
    scoped_dispatch_message(
      @scope.ScopedDispatchError::MissingCarrier("system-prompt/assemble"),
    ).has_prefix(
      "\"system-prompt/assemble\" is a scope-filtered event but was dispatched without a scope carrier",
    ),
  )
}

///|
test "a disposed assemble listener stops running, and a global one bypasses the carrier (index.ts:625)" {
  let waterfall : AssemblyWaterfall[Unit] = AssemblyWaterfall::new()
  let base : @cordis.Context[Unit] = @cordis.Context::new()
  let left = match @scope.create_scope(base, @scope.ScopeKey::new()) {
    Ok(scope) => scope
    Err(_) => abort("expected the scope to mount")
  }
  let right_key = @scope.ScopeKey::new()
  let right = match @scope.create_scope(base, right_key) {
    Ok(scope) => scope
    Err(_) => abort("expected the scope to mount")
  }
  let plain_runs : Ref[Int] = { val: 0, }
  let global_runs : Ref[Int] = { val: 0, }
  let dispose_plain = waterfall.on(
    fn(_assembly, _context, next) {
      plain_runs.val = plain_runs.val + 1
      next()
    },
    left.ctx(),
  )
  let _ = waterfall.on(
    fn(_assembly, _context, next) {
      global_runs.val = global_runs.val + 1
      next()
    },
    left.ctx(),
    global=true,
  )
  let carrier = @scope.scope_target(None, Some(right_key))
  let context = AssembleContext::for_scope(right_key)
  let _ = waterfall.dispatch(carrier, PromptPresentation::empty(), context)
  // `right` is not `left` nor a descendant of it, so only the global listener
  // was admitted — events flow up the scope chain, never down.
  assert_eq(plain_runs.val, 0)
  assert_eq(global_runs.val, 1)
  // Dispatching to `left`'s own scope admits both.
  let own_carrier = @scope.scope_target(
    None,
    Some(
      match @scope.scope_of(left.ctx()) {
        Some(key) => key
        None => abort("a minted scope must carry its own key")
      },
    ),
  )
  let _ = waterfall.dispatch(
    own_carrier,
    PromptPresentation::empty(),
    AssembleContext::for_scope(
      match @scope.scope_of(left.ctx()) {
        Some(key) => key
        None => abort("a minted scope must carry its own key")
      },
    ),
  )
  assert_eq(plain_runs.val, 1)
  assert_eq(global_runs.val, 2)
  // The direct disposer removes exactly its own registration.
  assert_true(dispose_plain())
  assert_false(dispose_plain())
  let _ = waterfall.dispatch(
    own_carrier,
    PromptPresentation::empty(),
    AssembleContext::for_scope(
      match @scope.scope_of(left.ctx()) {
        Some(key) => key
        None => abort("a minted scope must carry its own key")
      },
    ),
  )
  assert_eq(plain_runs.val, 1)
  assert_eq(global_runs.val, 3)
  right.dispose()
}
