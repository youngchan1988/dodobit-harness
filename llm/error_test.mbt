// Blackbox tests for the harness error base and its cause rendering.
//
// `error.ts` has no dedicated spec; these cases cite the module's own function
// semantics. The classifier cases live in `tests/service.spec.ts:105-135`, which
// covers the two regular-expression classifiers this stage does not port.

///|
test "carries a stable machine-routable code beside the message (error.ts:13 HarnessError)" {
  let failure : Error = @llm.harness_error("no adapter for model", "NO_ADAPTER")
  assert_true(@llm.is_harness_error(failure))
  match failure {
    @llm.HarnessError(message, code, cause) => {
      assert_eq(message, "no adapter for model")
      assert_eq(code, "NO_ADAPTER")
      assert_true(cause is None)
    }
    _ => abort("expected a harness error")
  }
}

///|
test "narrows a harness error and rejects any other raised value (error.ts:161 isHarnessError)" {
  assert_true(@llm.is_harness_error(@llm.harness_error("bad", "INVARIANT")))
  assert_false(@llm.is_harness_error(Failure("plain failure")))
}

///|
test "renders a transport wrapper with its cause appended (error.ts:114 errorChain)" {
  let inner : Error = @llm.harness_error(
    "connect ECONNREFUSED 127.0.0.1:443", "TRANSPORT",
  )
  let wrapper : Error = @llm.harness_error(
    "fetch failed",
    "TRANSPORT",
    cause=inner,
  )
  assert_eq(
    @llm.error_chain(wrapper),
    "fetch failed: connect ECONNREFUSED 127.0.0.1:443",
  )
}

///|
test "skips a cause that repeats the wrapper message verbatim (error.ts:138)" {
  let repeated : Error = @llm.harness_error("fetch failed", "NO_ADAPTER")
  let wrapper : Error = @llm.harness_error(
    "fetch failed",
    "TRANSPORT",
    cause=repeated,
  )
  assert_eq(@llm.error_chain(wrapper), "fetch failed")
}

///|
test "renders a nested chain outermost first (error.ts:141)" {
  let deepest : Error = @llm.harness_error("socket closed", "TRANSPORT")
  let middle : Error = @llm.harness_error(
    "fetch failed",
    "TRANSPORT",
    cause=deepest,
  )
  let outer : Error = @llm.harness_error(
    "attempt 1 failed",
    "RETRY",
    cause=middle,
  )
  assert_eq(
    @llm.error_chain(outer),
    "attempt 1 failed: fetch failed: socket closed",
  )
}

///|
test "renders a raised value that is not a harness error as its message (error.ts:129 errorChain)" {
  assert_eq(@llm.error_chain(Failure("plain failure")), "plain failure")
}

///|
test "exposes the canonical provider-neutral codes (error.ts:25-48,172)" {
  assert_eq(@llm.CONTEXT_WINDOW_EXCEEDED_CODE, "CONTEXT_WINDOW_EXCEEDED")
  assert_eq(@llm.QUOTA_EXCEEDED_CODE, "QUOTA")
  assert_eq(@llm.ACCOUNT_QUOTA_EXCEEDED_CODE, "ACCOUNT_QUOTA")
  assert_eq(@llm.EMPTY_RESPONSE_CODE, "EMPTY_RESPONSE")
  assert_eq(@llm.INVALID_CREDENTIAL_CODE, "INVALID_CREDENTIAL")
  assert_eq(@llm.IMAGE_OFFLOAD_REQUIRED_CODE, "IMAGE_OFFLOAD_REQUIRED")
}

///|
suberror ForeignError {
  ForeignError
}

///|
test "falls back to the raised value's own rendering outside the harness vocabulary (error.ts:129 errorChain)" {
  // MoonBit offers no generic message accessor for a suberror, so a failure
  // this module does not know renders through `Error::to_string`.
  assert_true(@llm.error_chain(ForeignError).contains("ForeignError"))
}
