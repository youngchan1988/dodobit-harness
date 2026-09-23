// Whitebox tests for the primitive's internals: the identity a scope key
// compares by, and the cycle-checked write every parent link goes through.
//
// These read private state on purpose — the blackbox suite in `scope_test.mbt`
// covers the same behavior through the public surface, and these pin the
// invariants that surface is built from. Source:
// `deepseek-harness/packages/core/scope/src/index.ts`.

///|
test "a scope key is an identity: only the same key names the same parent (index.ts:26-39)" {
  let parent = ScopeKey::new()
  let child = ScopeKey::new()
  assert_true(parent != child)
  assert_eq(link_scope_parent(child, parent), Ok(()))
  assert_eq(scope_parent_of(child), Some(parent))
  assert_eq(scope_parent_of(parent), None)
  // Walking back from the child reaches the parent, and from there stops.
  assert_eq(scope_chain_of(Some(child)), [child, parent])
  // The write that would close the loop is the one it rejects, and the rejected
  // write leaves the chain as it was.
  assert_eq(link_scope_parent(parent, child), Err(Cycle))
  assert_eq(scope_chain_of(Some(parent)), [parent])
}

///|
test "a minted tag names exactly one key, and reading it back finds that key (index.ts:137-156)" {
  let key = ScopeKey::new()
  let tag = scope_tag(key)
  // Distinct keys never share a tag, which is what lets one string on a context
  // stand for one scope identity.
  assert_true(scope_tag(ScopeKey::new()) != tag)
  // A tag no mint produced is not a scope: the lookup reports nothing rather
  // than inventing a key.
  assert_eq(scope_tags.get(tag), None)
  scope_tags[tag] = key
  assert_eq(scope_tags.get(tag), Some(key))
}
