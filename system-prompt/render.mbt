// Rendering one assembly into model-facing text: strict `{{variable}}`
// interpolation, the joined prompt, and the runtime-context snapshot.
//
// Ported from deepseek-harness `packages/core/system-prompt/src/index.ts`
// (`renderPrompt` at `:290-296`, `renderContextSnapshot` at `:302-304`,
// `joinContextSections` at `:314-316`, `renderContextSections` at `:330-337`,
// `interpolate` at `:340-377`, and `resolveContext` at `:380-387`).
//
// Deviations from the TS source:
// - The three renderers return `Result[_, String]` where TS throws: an
//   interpolation failure is the caller's to handle, and the port's `Err`
//   carries the same message the TS `Error` did.
// - `VARIABLE_NAME` and `GROUP_AT` are regular expressions in TS; the port
//   scans UTF-16 code units directly. JS string indices are code-unit offsets
//   and so are MoonBit's, so `indexOf` / `slice` / `exec` map one for one onto
//   `find_from` / `slice_units` / `group_at`, including where a surrogate pair
//   sits between the braces.
// - `Object.hasOwn(variables, name)` becomes `Map::contains`, which already
//   answers only for own keys; the TS `{{constructor}}` hazard is a prototype
//   chain the port does not have, and the case is kept in the tests as the
//   plain "unregistered name" it reduces to.
// - `Object.keys(variables)` is the map's insertion order, which the ported
//   `Map` keeps.
// - `renderPrompt` trims each section and drops whitespace-only text after the
//   0.2.3-alpha.2 sync, and a retirement record never reaches the model as
//   instructions. The ES trim sets live in `types.mbt` because `llm`'s helper
//   is package-private.

///|
/// Which registry input an interpolated text came from, for diagnostics.
/// Source: `index.ts:343` — the `'section' | 'context'` argument.
priv enum TextKind {
  Section
  Context
}

///|
/// The label one kind contributes to a diagnostic.
/// Source: `index.ts:353`, `:362`, `:367`, `:371`.
fn TextKind::label(self : TextKind) -> String {
  match self {
    Section => "section"
    Context => "context"
  }
}

///|
/// Valid variable names: how they are written between the braces.
/// Source: `index.ts:196` `VARIABLE_NAME = /^[a-z][a-z0-9_]*$/`.
fn is_variable_name(name : String) -> Bool {
  let length = name.length()
  if length == 0 {
    return false
  }
  let first = name[0].to_int()
  if first < 97 || first > 122 {
    return false
  }
  let mut index = 1
  while index < length {
    let unit = name[index].to_int()
    let is_lower = unit >= 97 && unit <= 122
    let is_digit = unit >= 48 && unit <= 57
    if !is_lower && !is_digit && unit != 95 {
      return false
    }
    index = index + 1
  }
  true
}

///|
/// The code-unit value of `{` or `}`.
/// Source: `index.ts:199` `GROUP_AT = /^\{\{([^{}]*)\}\}/` — the character
/// class the scan stops on.
fn is_brace(unit : Int) -> Bool {
  unit == 123 || unit == 125
}

///|
/// Where `needle` next occurs in `text` at or after `from`, or `-1`.
/// Source: `index.ts:348` / `:352` / `:376` — `String.prototype.indexOf`.
fn find_from(text : String, needle : String, from : Int) -> Int {
  let length = text.length()
  let pattern = needle.length()
  if pattern == 0 {
    return if from < 0 { 0 } else { from }
  }
  let limit = length - pattern
  let mut index = if from < 0 { 0 } else { from }
  while index <= limit {
    let mut matched = true
    let mut offset = 0
    while offset < pattern {
      if text[index + offset] != needle[offset] {
        matched = false
        offset = pattern
      } else {
        offset = offset + 1
      }
    }
    if matched {
      return index
    }
    index = index + 1
  }
  -1
}

///|
/// `text[from:to]` with both ends clamped to the string, as `slice` does.
/// Source: `index.ts:353` / `:373` — `String.prototype.slice`.
fn slice_units(text : String, from : Int, to : Int) -> String {
  let length = text.length()
  let start = if from < 0 { 0 } else if from > length { length } else { from }
  let stop = if to < 0 { 0 } else if to > length { length } else { to }
  if stop <= start {
    ""
  } else {
    text[start:stop].to_owned()
  }
}

///|
/// The length of a complete `{{...}}` group starting at `open`, or `None` when
/// the text there is not one.
/// Source: `index.ts:199` `GROUP_AT = /^\{\{([^{}]*)\}\}/` — the inner class
/// excludes both braces, so the scan is deterministic.
fn group_at(text : String, open : Int) -> Int? {
  let length = text.length()
  if open + 1 >= length {
    return None
  }
  if text[open].to_int() != 123 || text[open + 1].to_int() != 123 {
    return None
  }
  let mut index = open + 2
  while index < length && !is_brace(text[index].to_int()) {
    index = index + 1
  }
  if index + 1 < length &&
    text[index].to_int() == 125 &&
    text[index + 1].to_int() == 125 {
    Some(index + 2 - open)
  } else {
    None
  }
}

///|
/// Interpolate strict `{{variable}}` references in one section or context.
/// Source: `index.ts:340-377` `interpolate`.
///
/// A lone `{{` with no later `}}` is literal prose; a `{{` that has one is
/// malformed. Substituted values are not scanned again, because the cursor
/// resumes past the whole group, not inside the replacement.
fn interpolate(
  name : String,
  text : String,
  variables : Map[String, String?],
  kind : TextKind,
) -> Result[String, String] {
  let mut result = ""
  let mut last = 0
  let mut open = find_from(text, "{{", 0)
  while open >= 0 {
    match group_at(text, open) {
      None => {
        // A later closing brace makes this malformed; otherwise it is literal
        // prose.
        if find_from(text, "}}", open + 2) >= 0 {
          return Err(
            "malformed prompt variable reference at \"" +
            slice_units(text, open, open + 16) +
            "…\" in " +
            kind.label() +
            " \"" +
            name +
            "\" (references are complete simple {{name}} groups)",
          )
        }
        result = result + slice_units(text, last, open + 2)
        last = open + 2
      }
      Some(length) => {
        // `{{}}` yields an empty name and follows the malformed-reference path.
        let reference = slice_units(text, open, open + length)
        let variable = slice_units(text, open + 2, open + length - 2)
        if !is_variable_name(variable) {
          return Err(
            "malformed prompt variable reference \"{{" +
            variable +
            "}}\" in " +
            kind.label() +
            " \"" +
            name +
            "\" (variable names match /^[a-z][a-z0-9_]*$/)",
          )
        }
        match variables.get(variable) {
          None => {
            let known = variables.keys().to_array()
            return Err(
              "unknown prompt variable \"{{" +
              variable +
              "}}\" in " +
              kind.label() +
              " \"" +
              name +
              "\"; registered variables: " +
              (if known.length() > 0 { known.join(", ") } else { "(none)" }),
            )
          }
          Some(None) =>
            return Err(
              "prompt variable \"{{" +
              variable +
              "}}\" has no value for this assembly (" +
              kind.label() +
              " \"" +
              name +
              "\")",
            )
          Some(Some(value)) => {
            result = result + slice_units(text, last, open) + value
            last = open + reference.length()
          }
        }
      }
    }
    open = find_from(text, "{{", last)
  }
  Ok(result + slice_units(text, last, text.length()))
}

///|
/// Resolve one registered runtime fact without assembling sections or tools.
/// Source: `index.ts:380-387` `resolveContext`.
fn resolve_context(
  entry : PromptContext,
  context : AssembleContext,
) -> AssembledContext {
  {
    name: entry.name,
    text: entry.text.resolve(context),
    interpolate: entry.interpolate,
  }
}

///|
/// Interpolate strict `{{variable}}` references, trim each section, drop empty
/// text, and join the rest with blank lines. Sections with `interpolate: false`
/// retain literal text except for surrounding whitespace; retirement notices
/// never reach the model as instructions. Malformed, unknown, or undefined
/// references in other sections fail.
/// Source: `index.ts:290-296` `renderPrompt` after the 0.2.3-alpha.2 sync.
pub fn render_prompt(assembly : PromptAssembly) -> Result[String, String] {
  let rendered : Array[String] = []
  for section in assembly.sections {
    if section.retire {
      continue
    }
    let text = match section.interpolate {
      Some(false) => section.text
      _ =>
        match
          interpolate(section.name, section.text, assembly.variables, Section) {
          Ok(text) => text
          Err(message) => return Err(message)
        }
    }
    let text = js_trim(text)
    if text.length() > 0 {
      rendered.push(text)
    }
  }
  Ok(rendered.join("\n\n"))
}

///|
/// The model-facing snapshot text for an already-rendered section list.
/// Source: `index.ts:314-316` `joinContextSections`.
pub fn join_context_sections(
  sections : Array[@llm.ContextSnapshotSection],
) -> String {
  let rendered : Array[String] = []
  for section in sections {
    rendered.push(section.text)
  }
  let body = rendered.join("\n\n")
  if body.length() == 0 {
    ""
  } else {
    "Current runtime context. This snapshot supersedes earlier runtime-context snapshots.\n\n" +
    body
  }
}

///|
/// The same snapshot, kept as the named contributions it was assembled from.
/// Contributions with `interpolate: false` preserve literal text instead of
/// resolving prompt variables.
/// Source: `index.ts:330-337` `renderContextSections`.
pub fn render_context_sections(
  assembly : PromptAssembly,
) -> Result[Array[@llm.ContextSnapshotSection], String] {
  let sections : Array[@llm.ContextSnapshotSection] = []
  for context in assembly.contexts {
    let text = match context.interpolate {
      Some(false) => context.text
      _ =>
        match
          interpolate(context.name, context.text, assembly.variables, Context) {
          Ok(text) => text
          Err(message) => return Err(message)
        }
    }
    if text.length() > 0 {
      sections.push({ name: context.name, text, })
    }
  }
  Ok(sections)
}

///|
/// Render the complete dynamic context snapshot, preserving literal
/// contributions.
/// Source: `index.ts:302-304` `renderContextSnapshot`.
pub fn render_context_snapshot(
  assembly : PromptAssembly,
) -> Result[String, String] {
  let sections = match render_context_sections(assembly) {
    Ok(sections) => sections
    Err(message) => return Err(message)
  }
  Ok(join_context_sections(sections))
}
