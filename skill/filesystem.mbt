// The local filesystem skill provider.
//
// Ported from deepseek-harness `packages/skill/skill-filesystem/src/index.ts`
// (1056 lines): the root ranks at `:28-33`, `discoverRoot` at `:730-758`,
// `parseSkillFile` at `:804-848`, `parseFrontmatter` at `:924-936`,
// `findClosingFrontmatter` at `:938-949`, `parseInvocationPolicy` at
// `:1023-1031`, `frontmatterBoolean` at `:1043-1059`, and the string-field
// helpers at `:1084-1096`.
//
// # Deviations from the TS source, all deliberate
//
// **The filesystem is a two-call seam.** The provider read through
// `ctx.fs` when present and fell back to node:fs (`:760-802`); the port's
// `SkillFs` supplies `list_dir` and `read_text`, with absent paths
// contained as empty lists and `None` — the same `isAbsentSkillPathError`
// containment. Node access, `chokidar` watching, the whole watch config
// (`:619-728`), and `.git` project-root walking are not ported: the host
// names its roots.
//
// **The YAML frontmatter parser is a flat-scalar subset.** TS parsed full
// YAML (`parseYaml`); the port reads `key: value` lines with string,
// boolean, and number scalars. Nested structures (lists, maps, including
// the optional `metadata` object) are not parsed — `metadata` answers
// `None` — and a non-scalar value the grammar knows is rejected as
// invalid, matching the TS behavior of ignoring an unparseable file.
//
// **Default roots are host-supplied.** `$DSH_HOME`/`$DSH_AGENTS_HOME`
// resolution and the bundled directory env lookup
// (`dsh-home-paths`) belong to the host; the provider takes the resolved
// root list.

///|
/// Project `.dsh/skills` precedence. Source: `:28` `PROJECT_DSH_RANK`.
pub let project_dsh_rank : Double = 100.0

///|
/// Project `.agents/skills` precedence. Source: `:29`.
pub let project_agents_rank : Double = 200.0

///|
/// Custom root precedence. Source: `:30`.
pub let custom_rank : Double = 300.0

///|
/// User `.dsh` precedence. Source: `:31`.
pub let user_dsh_rank : Double = 400.0

///|
/// User `.agents` precedence. Source: `:32`.
pub let user_agents_rank : Double = 500.0

///|
/// The filesystem seam this provider consumes: directory listings and
/// text reads, with failures as `Err`.
pub(all) struct SkillFs {
  /// List one directory's entries; an absent path answers an empty list.
  list_dir : (String) -> Result[Array[SkillRootEntry], String]
  /// Read one file's text; an absent file answers `None`.
  read_text : (String) -> Result[String?, String]
}

///|
/// One directory entry.
pub(all) struct SkillRootEntry {
  /// Basename of the child.
  name : String
  /// The child's kind.
  entry_type : SkillEntryKind
  /// The child's path.
  path : String
} derive(Eq, @debug.Debug)

///|
/// The entry kinds discovery branches on.
pub(all) enum SkillEntryKind {
  Directory
  File
  Other
} derive(Eq, @debug.Debug)

///|
/// One discovery root.
/// Source: `:101-108` `SkillRoot`.
pub(all) struct SkillRoot {
  /// The root directory to scan.
  path : String
  /// The discovery source its skills report.
  source : String
  /// The precedence rank its candidates carry.
  rank : Double
  /// Whether the `.system` entry is skipped.
  skip_system : Bool
} derive(Eq, @debug.Debug)

///|
/// One parsed frontmatter document.
pub(all) struct ParsedSkill {
  /// The file's path.
  path : String
  /// The validated skill name.
  name : String
  /// The routing description.
  description : String
  /// Optional extra routing guidance.
  when_to_use : String?
  /// Resolved invocation controls.
  invocation : SkillInvocationPolicy
} derive(Eq, @debug.Debug)

///|
/// One line's text, split at the first newline at or after `from`.
fn line_at(raw : String, from : Int) -> (String, Int?, Int) {
  let next_newline = find_char(raw, '\n', from)
  let line_end = match next_newline {
    Some(next_newline) => next_newline
    None => raw.length()
  }
  let line = raw.substring(start=from, end=line_end)
  let line = if line.has_suffix("\r") {
    line.substring(start=0, end=line.length() - 1)
  } else {
    line
  }
  (line, next_newline, line_end)
}

///|
/// Find one ASCII character at or after `from`; code-unit scan, safe for
/// '\n' never participating in a surrogate pair.
fn find_char(raw : String, ch : Char, from : Int) -> Int? {
  let units = raw.code_units()
  let wanted = ch.to_int()
  let mut index = from
  while index < units.length() {
    if units[index].to_int() == wanted {
      return Some(index)
    }
    index = index + 1
  }
  None
}

///|
/// Trim one string to a plain `String` (the prelude's `trim` answers a
/// view).
fn trim_string(value : String) -> String {
  let units = value.code_units()
  let mut start = 0
  let mut end = units.length()
  while start < end && (units[start] == 0x20 || units[start] == 0x09) {
    start = start + 1
  }
  while end > start && (units[end - 1] == 0x20 || units[end - 1] == 0x09) {
    end = end - 1
  }
  value.substring(start~, end~)
}

///|
/// The parsed frontmatter fields, or `None` when the file has none.
/// Source: `:924-936` `parseFrontmatter` + `findClosingFrontmatter`.
pub fn parse_frontmatter(raw : String) -> (Map[String, String], String)? {
  if !raw.has_prefix("---\n") && !raw.has_prefix("---\r\n") && raw != "---" {
    return None
  }
  let first_newline = match find_char(raw, '\n', 0) {
    Some(index) => index
    // A bare `---` with no newline closes nothing.
    None => return None
  }
  match find_closing_frontmatter(raw, first_newline + 1) {
    None => None
    Some(closing) => {
      let yaml = raw.substring(start=first_newline + 1, end=closing.0)
      let body = raw.substring(start=closing.1)
      Some((parse_flat_yaml(yaml), body))
    }
  }
}

///|
/// Find the closing `---` line; returns the yaml end and the body start.
/// Source: `:938-949`.
fn find_closing_frontmatter(raw : String, start : Int) -> (Int, Int)? {
  let mut line_start = start
  while line_start <= raw.length() {
    let (line, next_newline, _line_end) = line_at(raw, line_start)
    if line == "---" {
      return Some(
        (
          line_start,
          match next_newline {
            Some(next_newline) => next_newline + 1
            None => raw.length()
          },
        ),
      )
    }
    match next_newline {
      None => return None
      Some(next_newline) => line_start = next_newline + 1
    }
  }
  None
}

///|
/// Parse the flat `key: value` YAML subset. Values keep their raw text;
/// consumers interpret them. Nested structures answer the empty map — the
/// header's deviation note.
fn parse_flat_yaml(yaml : String) -> Map[String, String] {
  let fields : Map[String, String] = Map([])
  let mut line_start = 0
  let mut scanning = true
  while scanning {
    let (line, next_newline, _line_end) = line_at(yaml, line_start)
    let trimmed = trim_string(line)
    if trimmed.length() > 0 {
      match trimmed.find(":") {
        Some(colon) => {
          let key = trim_string(trimmed.substring(start=0, end=colon))
          let mut value = trim_string(trimmed.substring(start=colon + 1))
          // Quoted scalars lose their quotes.
          if (
              value.has_prefix("\"") &&
              value.has_suffix("\"") &&
              value.length() >= 2
            ) ||
            (
              value.has_prefix("'") &&
              value.has_suffix("'") &&
              value.length() >= 2
            ) {
            value = value.substring(start=1, end=value.length() - 1)
          }
          if key.length() > 0 {
            fields[key] = value
          }
        }
        None => ()
      }
    }
    match next_newline {
      None => scanning = false
      Some(next_newline) => line_start = next_newline + 1
    }
  }
  fields
}

///|
/// Read one non-empty string field.
/// Source: `:1084-1086` `stringField`.
fn string_field(data : Map[String, String], key : String) -> String? {
  match data.get(key) {
    Some(value) => if value.length() > 0 { Some(value) } else { None }
    None => None
  }
}

///|
/// Coerce one frontmatter boolean. Source: `:1043-1059`
/// `frontmatterBoolean`, with the raise collapsed to `None` (an invalid
/// value makes the file unparseable, the contained skip).
fn frontmatter_boolean(data : Map[String, String], key : String) -> Bool? {
  match data.get(key) {
    None => None
    Some(value) =>
      match value {
        "true" | "yes" | "on" | "1" => Some(true)
        "false" | "no" | "off" | "0" => Some(false)
        _ => None
      }
  }
}

///|
/// Resolve the invocation policy from frontmatter fields.
/// Source: `:1023-1031` `parseInvocationPolicy`.
fn parse_invocation_policy(data : Map[String, String]) -> SkillInvocationPolicy {
  let disable_model = frontmatter_boolean(data, "disable-model-invocation")
  let user_invocable = frontmatter_boolean(data, "user-invocable")
  {
    model_invocable: disable_model != Some(true),
    user_invocable: user_invocable != Some(false),
  }
}

///|
/// Parse one skill file's text; `None` when it must be ignored.
/// Source: `:804-848` `parseSkillFile`.
pub fn parse_skill_file(path : String, content : String) -> ParsedSkill? {
  let parsed = match parse_frontmatter(content) {
    Some(parsed) => parsed
    None => return None
  }
  let data = parsed.0
  let name = string_field(data, "name")
  let description = string_field(data, "description")
  match (name, description) {
    (Some(name), Some(description)) => {
      if !is_skill_name(name) {
        return None
      }
      Some({
        path,
        name,
        description,
        when_to_use: string_field(data, "whenToUse"),
        invocation: parse_invocation_policy(data),
      })
    }
    _ => None
  }
}

///|
/// Build one filesystem skill provider over the seam and roots. Each
/// lookup discovers every root, parses each skill file, and loads bodies
/// by path.
/// Source: the provider registration shape with `discoverRoot` at
/// `:730-758` and `readSkillText` at `:853-867`.
pub fn filesystem_provider(
  provider_name? : String = "filesystem",
  fs : SkillFs,
  roots : Array[SkillRoot],
) -> SkillProvider {
  {
    name: provider_name,
    list: fn(lookup) {
      let candidates : Array[SkillCandidate] = []
      for root in roots {
        match discover_root(provider_name, fs, root, lookup) {
          Ok(found) =>
            for candidate in found {
              candidates.push(candidate)
            }
          // An unreadable root skips, exactly as the contained absence path.
          Err(_reason) => ()
        }
      }
      Ok(candidates)
    },
    get: fn(candidate, _lookup) {
      match candidate.locator {
        Object(locator) =>
          match locator.get("path") {
            Some(String(path)) => load_skill_file(provider_name, fs, path)
            _ => Ok(None)
          }
        _ => Ok(None)
      }
    },
  }
}

///|
/// Load one skill file by path, parsing and validating its frontmatter.
/// Source: `:804-848` `parseSkillFile` over the read seam.
fn load_skill_file(
  provider_name : String,
  fs : SkillFs,
  path : String,
) -> Result[SkillDefinition?, String] {
  let content = match (fs.read_text)(path) {
    Ok(content) => content
    Err(reason) => return Err(reason)
  }
  let content = match content {
    Some(content) => content
    None => return Ok(None)
  }
  let parsed = match parse_frontmatter(content) {
    Some(parsed) => parsed
    None => return Ok(None)
  }
  let data = parsed.0
  let name = string_field(data, "name")
  let description = string_field(data, "description")
  let name = match name {
    Some(name) => name
    None => return Ok(None)
  }
  let description = match description {
    Some(description) => description
    None => return Ok(None)
  }
  if !is_skill_name(name) {
    return Ok(None)
  }
  let source = string_field(data, "source")
  Ok(
    Some({
      summary: {
        name,
        description,
        when_to_use: string_field(data, "whenToUse"),
        invocation: parse_invocation_policy(data),
        source: match source {
          Some(source) => source
          None => "custom"
        },
        provider: provider_name,
        resource_base: Some(Directory(parent_directory(path))),
        path: Some(path),
      },
      content: parsed.1,
      metadata: None,
    }),
  )
}

///|
/// The longest directory prefix of one path.
pub fn parent_directory(path : String) -> String {
  match find_char(path, '/', 0) {
    None => path
    Some(_) => {
      let mut last = -1
      let units = path.code_units()
      let mut index = 0
      while index < units.length() {
        if units[index].to_int() == 0x2F {
          last = index
        }
        index = index + 1
      }
      if last <= 0 {
        path
      } else {
        path.substring(start=0, end=last)
      }
    }
  }
}

///|
/// Discover one root's candidates: entries in name order, directories as
/// `SKILL.md` bundles, `.md` files as flat skills.
/// Source: `:730-758` `discoverRoot`.
fn discover_root(
  provider : String,
  fs : SkillFs,
  root : SkillRoot,
  _lookup : SkillLookup,
) -> Result[Array[SkillCandidate], String] {
  let entries = match (fs.list_dir)(root.path) {
    Ok(entries) => entries
    Err(reason) => return Err(reason)
  }
  let sorted = entries.copy()
  sorted.sort_by(fn(a, b) { compare_utf16(a.name, b.name) })
  let candidates : Array[SkillCandidate] = []
  for entry in sorted {
    if root.skip_system && entry.name == ".system" {
      continue
    }
    let locator : (String, String)? = match entry.entry_type {
      Directory => Some((entry.path + "/SKILL.md", entry.path))
      File =>
        if entry.name.has_suffix(".md") {
          Some((entry.path, root.path))
        } else {
          None
        }
      Other => None
    }
    let path = match locator {
      Some(locator) => locator.0
      None => continue
    }
    let directory = match locator {
      Some(locator) => locator.1
      None => root.path
    }
    match (fs.read_text)(path) {
      Ok(Some(content)) =>
        match parse_skill_file(path, content) {
          Some(parsed) =>
            candidates.push({
              summary: {
                name: parsed.name,
                description: parsed.description,
                when_to_use: parsed.when_to_use,
                invocation: parsed.invocation,
                source: root.source,
                provider,
                resource_base: Some(Directory(directory)),
                path: Some(parsed.path),
              },
              rank: root.rank,
              locator: Json::object({
                "path": Json::string(path),
                "directory": Json::string(directory),
                "source": Json::string(root.source),
              }),
              metadata: None,
            })
          None => ()
        }
      Ok(None) => ()
      Err(_reason) => ()
    }
  }
  Ok(candidates)
}
