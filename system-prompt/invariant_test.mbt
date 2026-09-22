// Blackbox tests for the package-owned assembly invariant.
//
// Every case mirrors one in
// `deepseek-harness/packages/core/system-prompt/tests/invariant.spec.ts`, named
// with the line it comes from. The TS spec drives `validateAssembly` through a
// registered companion plugin that wraps the assembly waterfall; the port keeps
// the pure function and its verdicts, because the invariants service and the
// fiber-carrying dispatch event it installs against have no counterpart here
// (`scope/invariant.mbt` documents the same reduction for its own check).
//
// The two `typeof` cases the TS spec also covers — a non-string section text
// and a non-string variable value — are not portable: `AssembledSection::text`
// is `String` and `PromptAssembly::variables` maps to `String?`, so neither can
// be built. They are dropped rather than restated as dead branches.

///|
/// A well-formed authoritative assembly.
/// Source: `invariant.spec.ts:14-19` `valid`.
fn well_formed() -> @system_prompt.PromptAssembly {
  {
    sections: [{ name: "identity", text: "prompt", interpolate: None, }],
    contexts: [{ name: "policy", text: "current policy", }],
    tools: [
      { name: "echo", description: "Echo", parameters: Json::object({}), },
    ],
    variables: variables([("cwd", Some("/repo")), ("optional", None)]),
  }
}

///|
test "accepts a well-formed authoritative assembly (invariant.spec.ts:29)" {
  assert_eq(@system_prompt.validate_assembly(well_formed()), Ok(()))
}

///|
test "rejects an empty section name (invariant.spec.ts:36)" {
  let assembly = well_formed()
  assembly.sections.push({ name: "", text: "x", interpolate: None, })
  assert_eq(
    expect_err(@system_prompt.validate_assembly(assembly)),
    "assembled section names must be non-empty",
  )
}

///|
test "rejects a duplicated section name (invariant.spec.ts:37)" {
  let assembly = well_formed()
  assembly.sections.push({ name: "x", text: "a", interpolate: None, })
  assembly.sections.push({ name: "x", text: "b", interpolate: None, })
  assert_eq(
    expect_err(@system_prompt.validate_assembly(assembly)),
    "assembled section name \"x\" is duplicated",
  )
}

///|
test "rejects an empty context name (invariant.spec.ts:38)" {
  let assembly = well_formed()
  assembly.contexts.push({ name: "", text: "x", })
  assert_eq(
    expect_err(@system_prompt.validate_assembly(assembly)),
    "assembled context names must be non-empty",
  )
}

///|
test "rejects a duplicated context name (invariant.spec.ts:39)" {
  let assembly = well_formed()
  assembly.contexts.push({ name: "x", text: "a", })
  assembly.contexts.push({ name: "x", text: "b", })
  assert_eq(
    expect_err(@system_prompt.validate_assembly(assembly)),
    "assembled context name \"x\" is duplicated",
  )
}

///|
test "rejects an empty tool name (invariant.spec.ts:41)" {
  let assembly = well_formed()
  assembly.tools.push({
    name: "",
    description: "x",
    parameters: Json::object({}),
  })
  assert_eq(
    expect_err(@system_prompt.validate_assembly(assembly)),
    "assembled tool names must be non-empty",
  )
}

///|
test "rejects an invalid assembled variable name (invariant.spec.ts:42)" {
  let assembly = well_formed()
  assembly.variables["Bad"] = Some("x")
  assert_eq(
    expect_err(@system_prompt.validate_assembly(assembly)),
    "assembled variable name \"Bad\" is invalid",
  )
}
