// Blackbox tests pinning the two centrally allocated placement tables.
//
// The tables are data, so nothing else notices when a constant is edited: the
// registry cases only check the shape of whatever table exists (integral,
// spread out, orders pairwise distinct — see "keeps repository section
// placements unique, integral, and at least ten apart" and "keeps repository
// context placements unique and integral"). These cases name the placements the
// two compositions agree on and compare them with the TS source
// (`packages/core/system-prompt/src/index.ts:160-163` and `:171-178`).

///|
/// Reject a name list that declares the same placement twice.
fn expect_unique_names(table : String, names : Array[String]) -> Unit {
  let seen : Map[String, Unit] = Map([])
  for name in names {
    if seen.contains(name) {
      abort("\{table} declares \"\{name}\" more than once")
    }
    seen[name] = ()
  }
}

///|
test "places the runtime contexts every cached prompt shares (index.ts:170-179)" {
  assert_eq(@system_prompt.context_order("WORKING_DIRECTORY"), Some(100))
  // Process-specific paths and endpoints stay out of the cached system prompt,
  // so they land after every reusable context. The 0.2.3-alpha.2 sync moved
  // the plugin CLI list here and retired the team-identity slot.
  assert_eq(@system_prompt.context_order("HARNESS_SOURCE"), Some(200))
  assert_eq(@system_prompt.context_order("WEB_SURFACE"), Some(210))
  assert_eq(@system_prompt.context_order("PLUGIN_CLIS"), Some(220))
  assert_eq(@system_prompt.context_order("TEAM_IDENTITY"), None)
}

///|
test "places the tool sections added by the 0.2.3-alpha.2 sync (index.ts:131-165)" {
  assert_eq(@system_prompt.section_order("TOOL_APPLY_PATCH"), Some(1350))
  assert_eq(@system_prompt.section_order("TOOL_PTY_PANEL"), Some(1710))
  assert_eq(@system_prompt.section_order("TOOL_SCHEDULE"), Some(2500))
}

///|
test "keeps the section-side harness placements the contexts restate (index.ts:160-163)" {
  // The same two names exist in both tables on purpose: a section renders them
  // into the prompt, a context re-places them. Dropping either side would send
  // a composition's placement to the wrong end of the prompt.
  assert_eq(@system_prompt.section_order("HARNESS_SOURCE"), Some(10000))
  assert_eq(@system_prompt.section_order("WEB_SURFACE"), Some(10100))
}

///|
test "declares no TOOL_CORDIS section placement (index.ts:131-165)" {
  assert_eq(@system_prompt.section_order("TOOL_CORDIS"), None)
}

///|
test "declares each placement name at most once per table (index.ts:131-179)" {
  expect_unique_names("section", @system_prompt.section_order_names())
  expect_unique_names("context", @system_prompt.context_order_names())
  // An empty table would make every case above pass vacuously.
  assert_true(@system_prompt.section_order_names().length() > 0)
  assert_true(@system_prompt.context_order_names().length() > 0)
}
