// Blackbox tests for `SessionPreparation`.
//
// `preparation.ts` (49 lines) has no native spec: it is covered by the
// persistence providers that own an unpublished Session. There is no such
// provider on this branch, so these cases take their source from the module's
// own semantics — its doc comment and the `[Symbol.dispose]` body — and pin
// the three properties it claims: the preparation carries the exact session,
// disposal is synchronous and idempotent, and a provider's release callback
// runs exactly once, only when the preparation is disposed.

///|
test "carries the exact session it was created for (preparation.ts:24)" {
  let session = detached_session("prepared")
  let preparation = @session.SessionPreparation::create(session)
  assert_true(physical_equal(preparation.session, session))
}

///|
test "runs the provider release callback once on disposal (preparation.ts:44)" {
  let calls : Array[Unit] = []
  let preparation = @session.SessionPreparation::create(
    detached_session("released"),
    options={ release: Some(() => calls.push(())), },
  )
  // Creating a preparation never releases: the provider still owns the session.
  assert_eq(calls.length(), 0)

  preparation.dispose()
  assert_eq(calls.length(), 1)
}

///|
test "disposal is idempotent (preparation.ts:44)" {
  let calls : Array[Unit] = []
  let preparation = @session.SessionPreparation::create(
    detached_session("idempotent"),
    options={ release: Some(() => calls.push(())), },
  )
  preparation.dispose()
  preparation.dispose()
  preparation.dispose()
  assert_eq(calls.length(), 1)
}

///|
test "disposal without a release callback is a no-op (preparation.ts:47)" {
  let session = detached_session("no-release")
  let preparation = @session.SessionPreparation::create(session, options={
    release: None,
  })
  // `options ?? {}` at the TS create site is the port's absent argument: a
  // preparation with no provider state still disposes cleanly.
  preparation.dispose()
  // Disposal releases PROVIDER state; it must not touch the session, which
  // stays intact and usable.
  assert_true(physical_equal(preparation.session, session))
  let _ = appended(session, @session.TurnStart({ turn: 1, }))
  assert_eq(session.seq().value, 1)
}

///|
test "an absent options record is the same as an explicit empty one (preparation.ts:40)" {
  let session = detached_session("bare")
  let preparation = @session.SessionPreparation::create(session)
  preparation.dispose()
  // Same observable as the explicit `release: None` case above.
  assert_true(physical_equal(preparation.session, session))
  let _ = append_user(session, "u1", "still usable")
  assert_eq(session.seq().value, 1)
}
