// Whitebox tests for the store's internals: the table generation a drain
// replaces, the position an upsert keeps, and the checks a removal resolves.
//
// These read private state on purpose — the blackbox suite in `store_test.mbt`
// covers the same behavior through the public surface, and these pin the
// invariants that surface is built from. Source:
// `deepseek-harness/packages/core/scope/src/store.ts`.

///|
test "a drain enters a new table generation, which is what detaches the old cursors (store.ts:52)" {
  let entries : NamedEntries[Int] = NamedEntries::new(fn(name) {
    "duplicate: " + name
  })
  let first = entries.table.id
  let undo = entries.insert("a", 1).unwrap()
  // An insertion into a live generation keeps it.
  assert_eq(entries.table.id, first)

  undo()
  // The undo that emptied the table entered a new generation, which is the
  // generation the next insertion joins.
  assert_true(entries.table.id != first)
  let second = entries.table.id
  // A spent undo is a no-op, so it cannot replace the generation it no longer
  // belongs to.
  undo()
  let _ = entries.insert("b", 2).unwrap()
  assert_eq(entries.table.id, second)
  assert_eq(entries.table.order, ["b"])
}

///|
test "an upsert keeps a name's original position, which is what merge layers on (store.ts:212-215)" {
  let table : Table[String, Int] = Table::new()
  table.insert("a", 1)
  table.insert("b", 2)
  table.insert("a", 3)
  assert_eq(table.order, ["a", "b"])
  assert_eq(table.get("a"), Some(3))

  // Removal takes the key out of both halves of the table, and reports whether
  // it was there to begin with.
  assert_true(table.remove("a"))
  assert_eq(table.order, ["b"])
  assert_eq(table.get("a"), None)
  assert_false(table.remove("a"))
  assert_false(table.is_empty())
  assert_true(table.remove("b"))
  assert_true(table.is_empty())
}
