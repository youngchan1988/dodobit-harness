// Package-owned prompt-assembly invariants.
//
// Ported from deepseek-harness `packages/core/system-prompt/src/invariant.ts`
// (60 lines).
//
// Deviations from the TS source:
// - TS installs a Cordis companion plugin (`name` / `inject` / `apply`) into
//   the `invariants` service and wraps the `system-prompt/assemble` waterfall
//   with a `global`, `prepend`ed listener that validates what `next()` returned.
//   Neither the invariants service nor a fiber-carrying dispatch event is part
//   of the ported surface, so what survives is the check the companion ran, as
//   a pure function over an authoritative assembly — the same treatment
//   `scope/invariant.mbt` gave the scoped-dispatch check.
// - `fail(message)` becomes `Err(String)`, and the check reports the FIRST
//   failure, as the TS `fail` throwing does.
// - The two `typeof` guards (`section.text must be a string` at `:22`, and
//   `context.text must be a string` at `:30`, and the variable value check at
//   `:39-41`) have no MoonBit counterpart: `AssembledSection::text` and
//   `AssembledContext::text` are `String`, and `PromptAssembly::variables`
//   maps to `String?`, so a non-string cannot reach here. They are dropped
//   rather than restated as dead branches.
// - `JSON.stringify(name)` in the duplication message becomes `"\"name\""`,
//   since the port's names are already strings.

///|
/// Validate the authoritative assembly returned by the waterfall.
/// Source: `invariant.ts:16-43` `validateAssembly`.
pub fn validate_assembly(assembly : PromptAssembly) -> Result[Unit, String] {
  let section_names : Map[String, Unit] = Map([])
  for section in assembly.sections {
    if section.name.length() == 0 {
      return Err("assembled section names must be non-empty")
    }
    if section_names.contains(section.name) {
      return Err(
        "assembled section name \"" + section.name + "\" is duplicated",
      )
    }
    section_names[section.name] = ()
  }
  let context_names : Map[String, Unit] = Map([])
  for context in assembly.contexts {
    if context.name.length() == 0 {
      return Err("assembled context names must be non-empty")
    }
    if context_names.contains(context.name) {
      return Err(
        "assembled context name \"" + context.name + "\" is duplicated",
      )
    }
    context_names[context.name] = ()
  }
  for tool in assembly.tools {
    if tool.name.length() == 0 {
      return Err("assembled tool names must be non-empty")
    }
  }
  for name in assembly.variables.keys().to_array() {
    if !is_variable_name(name) {
      return Err("assembled variable name \"" + name + "\" is invalid")
    }
  }
  Ok(())
}
